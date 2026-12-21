import Combine
import CoreLocation
import Foundation
import LongdoMapFramework
@_spi(MapConductorDriver) import MapConductorCore
import UIKit

/// Renders MapConductor markers as native `longdo.Marker` overlays on `map.Overlays`. Longdo keeps
/// native markers pinned to their lon/lat as the map moves, so no screen-space projection is needed.
/// Click/drag are routed from the SDK's overlay events (matched to the nearest marker, since the
/// bridge does not expose a stable overlay id in Swift). Mirrors android-for-longdo's marker layer.
@MainActor
final class LongdoMarkerController {
    private weak var bridge: LongdoBridge?
    private var states: [String: MarkerState] = [:]
    private var objects: [String: LongdoMap.LDObject] = [:]
    private var subscriptions: [String: AnyCancellable] = [:]

    /// Geo→view projection supplied by the map-view coordinator, used for tap hit-testing.
    var projector: ((GeoPointProtocol) -> CGPoint?)?

    /// When set, drop/bounce animations run on the screen-space overlay layer shared with the
    /// other providers: the icon falls from above the map's top edge down to the marker while
    /// the native DOM marker stays hidden (mirrors android-for-longdo, where the marker layer
    /// animates the icon in screen space).
    var animationOverlay: (any MarkerAnimationOverlayHost)?

    /// The animation each marker's running overlay run plays (their DOM markers stay hidden).
    /// A different animation requested meanwhile starts over (the latest run shows the marker).
    private var animatingIds: [String: MarkerAnimation] = [:]
    /// The overlay runs of each marker's animations: the latest one shows the marker.
    private let animationRuns = MarkerAnimationRuns()

    /// What each marker's DOM node was last built from.
    ///
    /// **同じ見た目なら作り直さないこと。** 作り直すと `Overlays.remove` → `Overlays.add` で
    /// `<img>` がいったん消えて出るため、地図を動かしている間ずっとマーカーがちらつく。
    /// SwiftUI はカメラが動くたびに `body` を評価し直す（`cameraPosition` が `@Published`）ので、
    /// `sync` はパンの 1 フレームごとに呼ばれる。
    /// ``LongdoMarkerTileRenderer`` が `appliedFingerprints` で同じことをしている。
    private var applied: [String: AppliedMarker] = [:]

    /// DOM へ流した内容。`hidden` は fingerprint に含まれない（アニメーション実行中かどうかは
    /// ``animatingIds`` 側が持つ）ので、ここで一緒に覚えておく。
    private struct AppliedMarker: Equatable {
        let fingerprint: MarkerFingerPrint
        let hidden: Bool
        /// DOM に書いた CSS の z-index（``drawOrder(_:)``）。これだけが変わったときは作り直さず、
        /// 入れ物の z-index を書き換える（``restackScript(_:)``）。
        let drawOrder: Int
    }

    /// 同じ zIndex の中を何段に分けるか（``drawOrder(_:)``）。Google と同じ 2^19 段（数十 m ごと）。
    /// ±(zIndexSpan + 1) × 2^19 を 0 以上へずらすと 0...2^31 − 1 で、CSS の z-index（32 ビット）に収まる。
    /// 以前は 2^12 段（緯度で約 0.044 度）で、近くに重なったマーカーは足した順になっていた。
    /// 段をまたいでも DOM は作り直さない（z-index だけ書き換える）ので、細かくしてもちらつかない。
    private static let drawOrderTieSteps = 1 << 19

    /// マーカー帯の中の重なり順（``MarkerDrawOrder``）を CSS の z-index にしたもの。大きいほど手前。
    /// 帯の外（ほかのオーバーレイ）とは Longdo のレイヤが分かれているので比べない。
    /// 負の z-index は地図の下へ沈みうるので、0 以上へずらす。
    private func drawOrder(_ marker: MarkerState) -> Int {
        MarkerDrawOrder.integerKey(
            zIndex: marker.zIndex,
            position: marker.position,
            tieSteps: Self.drawOrderTieSteps,
            frame: drawOrderFrame
        ) + (MarkerDrawOrder.zIndexSpan + 1) * Self.drawOrderTieSteps
    }

    /// 重なり順を出すときの地図の向き（``MarkerDrawOrder``）。
    private var drawOrderFrame: MarkerDrawOrder.Frame = .northUp

    /// DOM の入れ物に付ける番号（`data-mc-k`）。マーカー id は HTML にそのまま書けないので番号で引く。
    private var domKeys: [String: Int] = [:]
    private var nextDomKey = 0

    private func domKey(_ id: String) -> Int {
        if let key = domKeys[id] { return key }
        nextDomKey += 1
        domKeys[id] = nextDomKey
        return nextDomKey
    }

    /// 地図を回したら、同じ zIndex の中の順位（回したあとの画面で下ほど手前）を付け直す。
    ///
    /// DOM マーカーは作り直さず、入れ物の z-index だけを書き換える（作り直すとちらつく）。
    /// 0.5 度未満の回転では何もしない。
    func applyDrawOrderFrame(_ frame: MarkerDrawOrder.Frame) {
        guard frame.needsReorder(from: drawOrderFrame) else { return }
        drawOrderFrame = frame
        var updates: [String] = []
        for (id, marker) in states {
            guard let previous = applied[id] else { continue }
            let order = drawOrder(marker)
            if previous.drawOrder == order { continue }
            applied[id] = AppliedMarker(fingerprint: previous.fingerprint, hidden: previous.hidden, drawOrder: order)
            updates.append("\(domKey(id)):\(order)")
        }
        guard !updates.isEmpty, let bridge else { return }
        bridge.runJavaScript(Self.restackScript(updates))
    }

    private static func restackScript(_ updates: [String]) -> String {
        """
        (function () {
          var z = {\(updates.joined(separator: ","))};
          var wrappers = document.querySelectorAll('div[data-mc-k]');
          for (var i = 0; i < wrappers.length; i++) {
            var w = wrappers[i];
            var v = z[w.getAttribute('data-mc-k')];
            if (v === undefined) { continue; }
            w.setAttribute('data-mc-z', v);
            var p = w.parentElement;
            while (p && p !== document.body && getComputedStyle(p).position !== 'absolute') { p = p.parentElement; }
            if (p && p !== document.body) { p.style.zIndex = v; }
          }
        })();
        """
    }

    /// `DefaultMarkerIcon()` は初期化のたびにビットマップを描くので、1 つを使い回す
    /// （コアの ``AbstractMarkerController`` も同じく 1 度だけ作っている）。
    private static let defaultIcon = DefaultMarkerIcon()

    /// 位置以外がすべて同じか。同じなら DOM ノードを作り直さず `location` で動かせる。
    private static func differsOnlyByPosition(
        _ previous: MarkerFingerPrint,
        _ target: MarkerFingerPrint
    ) -> Bool {
        previous.id == target.id
            && previous.icon == target.icon
            && previous.clickable == target.clickable
            && previous.draggable == target.draggable
            && previous.zIndex == target.zIndex
            && previous.animation == target.animation
    }

    /// Called whenever a marker moves during a custom drag (used to keep its info bubble attached).
    var onDragVisualUpdate: ((String) -> Void)?

    private var draggingMarkerId: String?

    init(bridge: LongdoBridge?) {
        self.bridge = bridge
    }

    /// Hit-tests a map click against the markers' on-screen icon rects and dispatches the
    /// topmost hit's click callback. Markers are rendered with `pointer-events:none`, so all
    /// taps reach the map and arrive here as regular clicks — marker detection does NOT depend
    /// on the SDK's OverlayClick (mirrors android-for-longdo's handleMarkerTap). Returns true
    /// when a marker consumed the tap.
    func handleTap(_ point: GeoPoint) -> Bool {
        guard let projector, let tapPoint = projector(point) else { return false }
        guard let id = markerId(at: tapPoint, where: { $0.clickable }), let state = states[id] else { return false }
        state.onClick?(state)
        return true
    }

    // MARK: - Custom drag (long-press pickup, SDK marker dragging is never used)

    /// True when a draggable marker's icon covers the given view point.
    func hasDraggableMarker(at point: CGPoint) -> Bool {
        markerId(at: point, where: { $0.draggable }) != nil
    }

    /// Picks up the draggable marker under the given view point. Returns false when none is hit.
    func beginDrag(at point: CGPoint) -> Bool {
        guard let id = markerId(at: point, where: { $0.draggable }), let state = states[id] else { return false }
        draggingMarkerId = id
        state.onDragStart?(state)
        onDragVisualUpdate?(id)
        return true
    }

    func updateDrag(to position: GeoPoint) {
        guard let id = draggingMarkerId, let state = states[id] else { return }
        moveNativeMarker(id: id, to: position)
        state.position = position
        state.onDrag?(state)
        onDragVisualUpdate?(id)
    }

    func endDrag(at position: GeoPoint?) {
        guard let id = draggingMarkerId, let state = states[id] else {
            draggingMarkerId = nil
            return
        }
        if let position {
            moveNativeMarker(id: id, to: position)
            state.position = position
        }
        draggingMarkerId = nil
        state.onDragEnd?(state)
        onDragVisualUpdate?(id)
    }

    private func moveNativeMarker(id: String, to position: GeoPoint) {
        guard let obj = objects[id] else { return }
        _ = bridge?.objectCall(obj, method: "location", args: [position.clLocation, false])
    }

    /// Finds the marker at the view point. 選び方はコアの ``MarkerHitTest/pick`` と同じで、
    /// 指の下にアイコン（ラベル込み）が描かれているマーカーを、アンカーの近い別のマーカーより優先する。
    private func markerId(at screenPoint: CGPoint, where predicate: (MarkerState) -> Bool) -> String? {
        guard let projector else { return nil }
        return MarkerHitTest.pick(
            touchScreen: screenPoint,
            candidates: states.values.filter(predicate),
            state: { $0 },
            project: projector
        )?.id
    }

    func sync(_ markers: [MarkerState]) {
        let newIds = Set(markers.map { $0.id })
        for id in Set(states.keys).subtracting(newIds) {
            if let obj = objects[id] { bridge?.call("Overlays.remove", args: [obj]) }
            states.removeValue(forKey: id)
            objects.removeValue(forKey: id)
            applied.removeValue(forKey: id)
            domKeys.removeValue(forKey: id)
            subscriptions.removeValue(forKey: id)?.cancel()
        }
        for marker in markers {
            let isNew = states[marker.id] == nil
            states[marker.id] = marker
            addOrUpdate(marker)
            if isNew { subscribe(marker) }
            maybeStartAnimation(marker)
        }
        applyStackOrderIfNeeded()
    }

    /// 作り直した DOM マーカーがあるか。``applyStackOrderIfNeeded()`` が見る。
    private var needsStackOrder = false

    /// 重なり順を DOM に書く。
    ///
    /// SDK はマーカーごとに絶対配置の入れ物を作って `html` をその中へ入れるので、`html` 側の
    /// z-index は入れ物の外へ効かない（実機で、足した順のまま描かれた）。`data-mc-z` に
    /// 書いておいた値を、いちばん近い絶対配置の祖先（SDK の入れ物）の z-index へ写す。
    /// 作り直したマーカーがあったときだけ走らせる（パンのたびに走らせない）。
    private func applyStackOrderIfNeeded() {
        guard needsStackOrder, let bridge else { return }
        needsStackOrder = false
        bridge.runJavaScript(Self.stackOrderScript)
    }

    private static let stackOrderScript = """
        (function () {
          var wrappers = document.querySelectorAll('div[data-mc-z]');
          for (var i = 0; i < wrappers.length; i++) {
            var w = wrappers[i];
            var p = w.parentElement;
            while (p && p !== document.body && getComputedStyle(p).position !== 'absolute') { p = p.parentElement; }
            if (p && p !== document.body) { p.style.zIndex = w.getAttribute('data-mc-z'); }
          }
        })();
        """

    /// Starts the screen-space drop/bounce animation for a marker whose state requests one.
    /// The native DOM marker is rendered hidden while the overlay animates the icon; when the
    /// animation finishes the marker is rebuilt visible at its target. Without an overlay host
    /// the marker is simply shown at its target (no legacy geographic interpolation on Longdo).
    private func maybeStartAnimation(_ state: MarkerState) {
        guard let animation = state.getAnimation() else { return }
        guard animatingIds[state.id] != animation else { return }
        // Longdo's marker animation bypasses the core MarkerController and runs in this
        // screen-space overlay, so it must dispatch the same callbacks itself. Android's
        // Longdo overlay follows the same rule. RN uses onAnimateEnd to open an InfoBubble
        // only after the dropping marker has landed.
        state.onAnimateStart?(state)
        guard let overlay = animationOverlay else {
            state.onAnimateEnd?(state)
            state.animate(nil)
            addOrUpdate(state)
            applyStackOrderIfNeeded()
            return
        }
        let icon = (state.icon ?? DefaultMarkerIcon()).toBitmapIcon()
        let id = state.id
        animationRuns.play(
            on: overlay,
            state: state,
            icon: icon,
            animation: animation,
            duration: animation == .Bounce ? 2.0 : 0.3,
            hide: { animatingIds[id] = animation },
            show: { [weak self] in self?.animatingIds[id] = nil },
            ended: { [weak self] in
                guard let self else { return }
                state.onAnimateEnd?(state)
                // Rebuilt from the state registered now (nothing if it was removed).
                if let current = self.states[id], self.animatingIds[id] == nil {
                    self.addOrUpdate(current)
                    self.applyStackOrderIfNeeded()
                }
            }
        )
    }

    /// Route an overlay event to its marker and fire the click/drag callback. Longdo delivers
    /// the clicked overlay's `LDObject` as the payload, which we match against the stored
    /// objects for an exact id; coordinate payloads (if any) fall back to nearest-marker.
    func handleOverlayEvent(event: String, result: Any?) {
        guard let (id, state) = marker(for: result) else { return }
        let lower = event.lowercased()
        // Drag payloads carry no coordinate: ask the native overlay where it is now.
        func currentCoordinate() -> CLLocationCoordinate2D? {
            if let coord = Self.location(from: result) { return coord }
            guard let obj = objects[id] else { return nil }
            return bridge?.objectCall(obj, method: "location", args: nil) as? CLLocationCoordinate2D
        }
        if lower.contains("drop") {
            if let coord = currentCoordinate() {
                state.position = GeoPoint(latitude: coord.latitude, longitude: coord.longitude, altitude: 0)
            }
            state.onDragEnd?(state)
        } else if lower.contains("drag") {
            if let coord = currentCoordinate() {
                state.position = GeoPoint(latitude: coord.latitude, longitude: coord.longitude, altitude: 0)
            }
            state.onDrag?(state)
        } else if lower.contains("click") {
            if state.clickable { state.onClick?(state) }
        }
    }

    private func marker(for result: Any?) -> (String, MarkerState)? {
        if let obj = result as? LongdoMap.LDObject,
           let id = objects.first(where: { $0.value == obj })?.key,
           let state = states[id] {
            return (id, state)
        }
        if let coord = Self.location(from: result) { return nearestMarker(to: coord) }
        return nil
    }

    /// Current state for a marker id (used by the info-bubble coordinator to resolve icons).
    func getMarkerState(for id: String) -> MarkerState? {
        states[id]
    }

    func clear() {
        for obj in objects.values { bridge?.call("Overlays.remove", args: [obj]) }
        states.removeAll()
        objects.removeAll()
        applied.removeAll()
        domKeys.removeAll()
        subscriptions.values.forEach { $0.cancel() }
        subscriptions.removeAll()
        animatingIds.removeAll()
    }

    private func addOrUpdate(_ marker: MarkerState) {
        guard let bridge else { return }
        // Markers with a pending or running drop/bounce animation are rendered invisible: the
        // screen-space overlay draws the falling icon and the DOM marker is rebuilt visible
        // when the animation finishes.
        let hidden = marker.getAnimation() != nil || animatingIds[marker.id] != nil
        let drawOrder = self.drawOrder(marker)
        let target = AppliedMarker(fingerprint: marker.fingerPrint(), hidden: hidden, drawOrder: drawOrder)
        if let previous = applied[marker.id], let existing = objects[marker.id] {
            // 同じものを作り直さない（ちらつきの原因。ブリッジ往復も PNG のエンコードも要らない）。
            if previous == target { return }
            // 位置（と、それで変わる重なり順）だけが変わったなら、DOM ノードは作り直さず
            // ネイティブ側で動かし、z-index だけ書き換える。
            if previous.hidden == target.hidden,
               previous.fingerprint == target.fingerprint
                || Self.differsOnlyByPosition(previous.fingerprint, target.fingerprint) {
                applied[marker.id] = target
                if previous.fingerprint != target.fingerprint {
                    _ = bridge.objectCall(existing, method: "location", args: [marker.position.clLocation, false])
                }
                if previous.drawOrder != target.drawOrder {
                    bridge.runJavaScript(Self.restackScript(["\(domKey(marker.id)):\(drawOrder)"]))
                }
                return
            }
        }
        applied[marker.id] = target
        if let existing = objects[marker.id] { bridge.call("Overlays.remove", args: [existing]) }
        let icon = (marker.icon ?? Self.defaultIcon).toBitmapIcon()
        // The SDK ignores the icon "offset" option (both for UIImage and html icons), so the
        // anchor point never reached Longdo JS. Anchor in the HTML itself instead: a zero-size
        // wrapper makes the SDK's default anchoring degenerate to the marker location, and the
        // absolutely-positioned <img> shifts by -anchor so the anchor point lands on the
        // location. CSS width/height keep the retina bitmap at its point size.
        let width = Int(icon.size.width.rounded())
        let height = Int(icon.size.height.rounded())
        let anchorX = Int((icon.size.width * icon.anchor.x).rounded())
        let anchorY = Int((icon.size.height * icon.anchor.y).rounded())
        let base64 = icon.bitmap.pngData()?.base64EncodedString() ?? ""
        // Every marker passes touches through to the map (pointer-events:none): an interactive
        // DOM marker would swallow touches before they reach the map. Clicks are detected by
        // our own hit test in handleTap, and dragging is implemented as a custom long-press
        // gesture in the map view (the SDK's marker dragging is never used).
        let html = "<div data-mc-k=\"\(domKey(marker.id))\" data-mc-z=\"\(drawOrder)\" style=\"width:0;height:0;position:relative;pointer-events:none;\">"
            + "<img src=\"data:image/png;base64,\(base64)\" "
            + "style=\"position:absolute;left:\(-anchorX)px;top:\(-anchorY)px;"
            + "width:\(width)px;height:\(height)px;max-width:none;display:block;"
            + "\(hidden ? "visibility:hidden;" : "")\"></div>"
        let options: [String: Any] = [
            "icon": ["html": html],
            "draggable": false,
            "clickable": marker.clickable,
            "weight": bridge.ldstatic("OverlayWeight", with: "Top"),
        ]
        let obj = bridge.ldobject("Marker", with: [marker.position.clLocation, options])
        bridge.call("Overlays.add", args: [obj])
        objects[marker.id] = obj
        needsStackOrder = true
    }

    private func subscribe(_ marker: MarkerState) {
        subscriptions[marker.id] = marker.onChange { [weak self] in
            guard let self, self.states[marker.id] != nil else { return }
            // During a custom drag the native overlay is moved directly; rebuilding it
            // here for every position change would flicker and fight the drag.
            if self.draggingMarkerId == marker.id { return }
            self.addOrUpdate(marker)
            self.applyStackOrderIfNeeded()
            self.maybeStartAnimation(marker)
        }
    }

    private func nearestMarker(to coord: CLLocationCoordinate2D) -> (String, MarkerState)? {
        var best: (String, MarkerState)?
        var bestDist = Double.greatestFiniteMagnitude
        for (id, state) in states {
            let dLat = state.position.latitude - coord.latitude
            let dLon = state.position.longitude - coord.longitude
            let dist = dLat * dLat + dLon * dLon
            if dist < bestDist { bestDist = dist; best = (id, state) }
        }
        // ~500m tolerance in squared degrees (loose; overlay events already target this marker).
        return bestDist < 0.05 ? best : nil
    }

    private static func location(from result: Any?) -> CLLocationCoordinate2D? {
        if let coord = result as? CLLocationCoordinate2D { return coord }
        if let dict = result as? [String: Any] {
            let lat = (dict["lat"] as? NSNumber)?.doubleValue ?? (dict["latitude"] as? NSNumber)?.doubleValue
            let lon = (dict["lon"] as? NSNumber)?.doubleValue ?? (dict["longitude"] as? NSNumber)?.doubleValue
            if let lat, let lon { return CLLocationCoordinate2D(latitude: lat, longitude: lon) }
            if let loc = dict["location"] as? [String: Any] {
                let la = (loc["lat"] as? NSNumber)?.doubleValue
                let lo = (loc["lon"] as? NSNumber)?.doubleValue
                if let la, let lo { return CLLocationCoordinate2D(latitude: la, longitude: lo) }
            }
        }
        return nil
    }
}
