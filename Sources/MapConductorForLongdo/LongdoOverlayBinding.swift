import CoreGraphics
import Foundation
@_spi(MapConductorDriver) import MapConductorCore

/// Owns and drives the Longdo overlay controllers, all using the official SDK's native overlay
/// objects (`longdo.Polyline` / `Polygon` / `Circle` / `Marker` / `Rectangle` / `Layer`):
/// - vector overlays (polyline / polygon / circle / ground image / raster) via the per-type core
///   controllers + renderers;
/// - markers via ``LongdoMarkerController``.
///
/// The map-view coordinator forwards content sync, taps, camera changes and overlay events here.
@MainActor
final class LongdoOverlayBinding {
    private let binder: MapViewBinder
    private var scope: MapViewScope { binder.scope }

    private let polylineController: LongdoPolylineController
    private let polygonController: LongdoPolygonController
    private let circleController: LongdoCircleController
    private let groundImageController: LongdoGroundImageController
    private let rasterController: LongdoRasterLayerController
    private let markerController: LongdoMarkerController

    /// カスケードの実行先。`MapViewControllerProtocol.dispatchOverlayTap` を呼ぶ。
    private weak var mapController: LongdoViewController?
    /// `clearOverlays()` で strategy（クラスタリングなど）のマーカーも消すために引く。持ち主は state。
    private weak var serviceRegistry: MapServiceRegistry?

    private var ready = false
    /// The marker list, as the scope's marker collector last handed it. It
    /// comes only when the list changes (the binder's identity check and the
    /// collector hand nothing for the same list, which SwiftUI sends on every
    /// camera frame: 850 ms a time for 144,000 street trees when it was
    /// sorted again each time). A marker's own changes while the list stays
    /// reach ``LongdoMarkerTileRenderer`` and ``LongdoMarkerController``
    /// through their own subscriptions.
    private var lastMarkers: [MarkerState] = []

    /// クラスタリングが接続されている間の描画対象。`nil` のときは通常の `content.markers`。
    ///
    /// android-for-longdo では `LongdoClusterMarkerRenderer` が `_markers` フローを
    /// 差し替えることでコンポーズオーバーレイの描画対象を切り替えている。iOS も同じく、
    /// クラスタ側が算出した「クラスタ＋可視単体」だけを描くために content のマーカーを覆う。
    private var clusterMarkers: [MarkerState]?

    /// Bridge kept to build the marker-tile Custom layer lazily (created only for large sets).
    private weak var bridge: LongdoBridge?
    /// Marker tiling options from the latest content sync.
    private var lastTiling: MarkerTilingOptions = .Disabled
    /// Latest camera, used to derive the native zoom for tiled-marker tap hit-testing.
    private var lastCamera: MapCameraPosition?
    /// Renders large, non-interactive marker sets as raster tiles (created on demand).
    private var markerTileRenderer: LongdoMarkerTileRenderer?

    init(
        bridge: LongdoBridge,
        binder: MapViewBinder,
        controller: LongdoViewController,
        serviceRegistry: MapServiceRegistry
    ) {
        self.bridge = bridge
        self.serviceRegistry = serviceRegistry
        self.binder = binder
        self.polylineController = LongdoPolylineController(bridge: bridge)
        self.polygonController = LongdoPolygonController(bridge: bridge)
        self.circleController = LongdoCircleController(bridge: bridge)
        self.groundImageController = LongdoGroundImageController(bridge: bridge)
        self.rasterController = LongdoRasterLayerController(bridge: bridge)
        self.markerController = LongdoMarkerController(bridge: bridge)
        self.mapController = controller
        // クリックカスケードとスロット解決がここから kind で引く。
        // **登録を忘れるとタップに反応しなくなる。**
        // マーカーはコアのコントローラではなく DOM 要素を直接扱う独自実装なので、
        // スロットには載せない（タップは handleMarkerTap で先に処理する）。
        controller.registerOverlayController(circleController)
        controller.registerOverlayController(polylineController)
        controller.registerOverlayController(polygonController)
        controller.registerOverlayController(groundImageController)
        controller.registerOverlayController(rasterController)
        controller.baseLayerSwitched = { [weak rasterController] in rasterController?.reattachAll() }
        controller.clearOverlaysHandler = { [weak self] in await self?.clearOverlays() }
        // Many polygons are drawn into raster tiles and shown as one raster
        // layer; taps still resolve against the original shapes.
        let polygonTiler = PolygonTiler()
        polygonTiler.onTemplate = { [weak rasterController] template, tileSize in
            if let template {
                await rasterController?.upsert(state: PolygonTiler.rasterLayerState(template: template, tileSize: tileSize))
            } else {
                await rasterController?.removeById(PolygonTiler.layerId)
            }
        }
        polygonController.tiler = polygonTiler
        // Many polylines likewise, in their own raster layer in the polyline band
        // (under the natively drawn polylines); taps still resolve against the original lines.
        let polylineTiler = PolylineTiler()
        polylineTiler.onTemplate = { [weak rasterController] template, tileSize in
            if let template {
                await rasterController?.upsert(state: PolylineTiler.rasterLayerState(template: template, tileSize: tileSize))
            } else {
                await rasterController?.removeById(PolylineTiler.layerId)
            }
        }
        polylineController.tiler = polylineTiler
        let circleTiler = CircleTiler()
        circleTiler.onTemplate = { [weak rasterController] template, tileSize in
            if let template {
                await rasterController?.upsert(state: CircleTiler.rasterLayerState(template: template, tileSize: tileSize))
            } else {
                await rasterController?.removeById(CircleTiler.layerId)
            }
        }
        circleController.tiler = circleTiler

        scope.polylineCollector.setShouldApply { [weak self] in self?.ready ?? false }
        scope.polygonCollector.setShouldApply { [weak self] in self?.ready ?? false }
        scope.circleCollector.setShouldApply { [weak self] in self?.ready ?? false }
        scope.groundImageCollector.setShouldApply { [weak self] in self?.ready ?? false }
        scope.rasterLayerCollector.setShouldApply { [weak self] in self?.ready ?? false }
        scope.markerCollector.setShouldApply { [weak self] in self?.ready ?? false }
    }

    /// Binds the scope's collectors to the controllers. The host hands what
    /// shows the bubbles and the marker animations: both need its projection.
    func bindOverlays(infoBubbles: any InfoBubbleHost) {
        binder.bindOverlays(
            // The list only: a marker's own changes reach the DOM markers and
            // the tile renderer through their own subscriptions.
            markers: OverlaySink(
                add: { [weak self] in self?.setMarkers($0) },
                update: { _ in }
            ),
            circles: OverlaySink(circleController),
            polylines: OverlaySink(polylineController),
            polygons: OverlaySink(polygonController),
            groundImages: OverlaySink(groundImageController),
            rasterLayers: OverlaySink(rasterController),
            infoBubbles: infoBubbles,
            // The screen-space drop/bounce layer shared with the other providers;
            // the DOM marker stays hidden while its icon animates there.
            markerAnimations: { [weak self] in self?.markerController.animationOverlay = $0 }
        )
    }

    func sync(_ content: MapViewContent) {
        binder.apply(content)
        polygonController.tiler?.refreshIfServerMoved()
        if polylineController.tiler?.setOptions(scope.polylineTilingOptions) == true { scope.polylineCollector.flush() }
        if circleController.tiler?.setOptions(scope.circleTilingOptions) == true { scope.circleCollector.flush() }
        polylineController.tiler?.refreshIfServerMoved()
        circleController.tiler?.refreshIfServerMoved()
        // Before the collector hands the list over (after its 5 ms window).
        lastTiling = scope.markerTilingOptions
    }

    private func setMarkers(_ states: [MarkerState]) {
        lastMarkers = states
        if ready { applyMarkers() }
    }

    /// クラスタリングが算出したマーカー一覧を反映する。`nil` を渡すと通常の content 経路へ戻す。
    func setClusterMarkers(_ markers: [MarkerState]?) {
        clusterMarkers = markers
        if ready { applyMarkers() }
    }

    /// Mark the map ready: flush gated collectors and apply markers now the SDK can accept overlays.
    func markReady() {
        ready = true
        binder.flush()
        applyMarkers()
    }

    /// Routes markers to the raster-tile path (large, non-interactive sets) or the interactive
    /// DOM-marker path. Draggable/animated markers always stay on the DOM path (a raster tile
    /// cannot be dragged/animated); the rest tile once they exceed `minMarkerCount`. Mirrors
    /// android-for-longdo's `useMarkerLayer` split so the "Bunch of markers" page renders one
    /// raster layer instead of thousands of DOM markers.
    private func applyMarkers() {
        // クラスタ接続中はクラスタ側の算出結果だけを描く。タイル化はクラスタと二重に
        // 間引くことになるので行わない（android も同様にコンポーズオーバーレイへ直行する）。
        if let clusterMarkers {
            markerTileRenderer?.clear()
            markerTileRenderer = nil
            markerController.sync(clusterMarkers)
            return
        }
        let interactive = lastMarkers.filter { $0.draggable || $0.getAnimation() != nil }
        let tileable = lastMarkers.filter { !$0.draggable && $0.getAnimation() == nil }
        let useTiling = lastTiling.enabled && tileable.count >= lastTiling.minMarkerCount
        if useTiling {
            ensureMarkerTileRenderer().render(tileable)
            markerController.sync(interactive)
        } else {
            markerTileRenderer?.clear()
            markerTileRenderer = nil
            markerController.sync(lastMarkers)
        }
    }

    private func ensureMarkerTileRenderer() -> LongdoMarkerTileRenderer {
        if let markerTileRenderer { return markerTileRenderer }
        let renderer = LongdoMarkerTileRenderer(bridge: bridge, tilingOptions: lastTiling)
        // タイル担当のマーカーがドラッグ可能・アニメーション付きになったら、DOM の経路へ
        // 移すために振り分け直す。
        renderer.onRouteChanged = { [weak self] in
            guard let self, self.ready else { return }
            self.applyMarkers()
        }
        markerTileRenderer = renderer
        return renderer
    }

    func setCurrentCamera(_ camera: MapCameraPosition) {
        lastCamera = camera
        // 回したら DOM マーカーの重なり順を付け直す（同じ zIndex なら画面で下ほど手前）。
        // タイルに焼いたマーカーは北が上のまま。
        markerController.applyDrawOrderFrame(MarkerDrawOrder.Frame(camera: camera))
        polylineController.setCurrentCameraPosition(camera)
        circleController.setCurrentCameraPosition(camera)
    }

    /// Current state for a marker id (used by the info-bubble coordinator to resolve icons).
    func markerState(for id: String) -> MarkerState? {
        markerController.getMarkerState(for: id)
    }

    /// Supplies the geo→view projection used for marker tap hit-testing.
    func setMarkerProjector(_ projector: @escaping (GeoPointProtocol) -> CGPoint?) {
        markerController.projector = projector
    }

    /// Hit-tests a map click against markers; returns true when a marker consumed the tap.
    /// Interactive DOM markers are tested first, then (for large sets) the tiled markers, both with
    /// the core ``MarkerHitTest/pick`` rule.
    func handleMarkerTap(_ point: GeoPoint) -> Bool {
        if markerController.handleTap(point) { return true }
        if let tileRenderer = markerTileRenderer, let project = markerController.projector {
            if let hit = tileRenderer.findMarkerAt(point, project: project) {
                if hit.clickable { hit.onClick?(hit) }
                return true
            }
        }
        return false
    }

    // MARK: - Custom marker drag (long-press pickup)

    func hasDraggableMarker(at point: CGPoint) -> Bool {
        markerController.hasDraggableMarker(at: point)
    }

    func beginMarkerDrag(at point: CGPoint) -> Bool {
        markerController.beginDrag(at: point)
    }

    func updateMarkerDrag(to position: GeoPoint) {
        markerController.updateDrag(to: position)
    }

    func endMarkerDrag(at position: GeoPoint?) {
        markerController.endDrag(at: position)
    }

    /// Observer notified with the marker id whenever a custom drag moves a marker.
    func setMarkerDragObserver(_ observer: @escaping (String) -> Void) {
        markerController.onDragVisualUpdate = observer
    }

    /// Route a native overlay event (marker click/drag) from the SDK bridge.
    func handleOverlayEvent(event: String, result: Any?) {
        markerController.handleOverlayEvent(event: event, result: result)
    }

    /// Route a map tap to vector-overlay hit testing (markers use their own native overlay events).
    /// オーバーレイのタップを 1 つだけ配送する。当たったら true。
    ///
    /// ## ★ 移行前は「先勝ち」ですらなかった
    ///
    /// 旧実装は circle / polyline / polygon / groundImage を **return せずに全部**
    /// 判定していたので、重なっているオーバーレイを 1 回のタップで**複数同時に**
    /// 配送していた。しかも呼び出し側が `onMapClick` を無条件に先に呼んでいたため、
    /// オーバーレイに当たっても地図クリックが飛んでいた（二重配送）。
    /// コアの `dispatchOverlayTap` に寄せて、どちらも直る。
    func handleTap(_ point: GeoPoint) -> Bool {
        mapController?.dispatchOverlayTap(position: point) ?? false
    }

    /// android-sdk の `clearOverlays()` と同じく、各オーバーレイのコントローラを空にする。
    /// `LongdoViewController.clearOverlaysHandler` から呼ばれる。
    func clearOverlays() async {
        markerController.clear()
        markerTileRenderer?.clear()
        await polylineController.clear()
        await polygonController.clear()
        await groundImageController.clear()
        await circleController.clear()
        await rasterController.clear()
        // strategy（クラスタリングなど）が描いたマーカーも消す。
        await serviceRegistry?.clearMarkerRendering()
    }

    func unbind() {
        markerController.clear()
        markerTileRenderer?.clear()
        markerTileRenderer = nil
        Task {
            await polylineController.clear()
            await polygonController.clear()
            await circleController.clear()
            await groundImageController.clear()
        }
        polylineController.destroy()
        polygonController.destroy()
        circleController.destroy()
        groundImageController.destroy()
        rasterController.destroy()
    }
}
