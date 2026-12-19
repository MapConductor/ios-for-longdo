import Combine
import CoreGraphics
import CoreLocation
import Foundation
import LongdoMapFramework
import MapConductorCore
import Swift
import SwiftUI
import UIKit
import _Concurrency
import _StringProcessing
import _SwiftConcurrencyShims
public protocol LongdoMapDesignTypeProtocol : MapConductorFoundation::MapDesignTypeProtocol where Self.Identifier == Swift::String {
  var layerName: Swift::String { get }
}
public typealias LongdoMapDesignType = any MapConductorForLongdo::LongdoMapDesignTypeProtocol
public struct LongdoDesign : MapConductorForLongdo::LongdoMapDesignTypeProtocol, Swift::Hashable {
  public let id: Swift::String
  public let layerName: Swift::String
  public let attributionRules: [MapConductorFoundation::AttributionRule]
  public init(id: Swift::String, layerName: Swift::String, attributionRules: [MapConductorFoundation::AttributionRule] = [])
  public func getValue() -> Swift::String
  public static let None: MapConductorForLongdo::LongdoDesign
  public static let Normal: MapConductorForLongdo::LongdoDesign
  public static let Easy: MapConductorForLongdo::LongdoDesign
  public static let Pastel: MapConductorForLongdo::LongdoDesign
  public static let PastelGray: MapConductorForLongdo::LongdoDesign
  public static let Hard: MapConductorForLongdo::LongdoDesign
  public static let Gray: MapConductorForLongdo::LongdoDesign
  public static let Light: MapConductorForLongdo::LongdoDesign
  public static let Night: MapConductorForLongdo::LongdoDesign
  public static let Dark: MapConductorForLongdo::LongdoDesign
  public static let Political: MapConductorForLongdo::LongdoDesign
  public static let Osm: MapConductorForLongdo::LongdoDesign
  public static let Satellite: MapConductorForLongdo::LongdoDesign
  public static let Hybrid: MapConductorForLongdo::LongdoDesign
  public static let all: [MapConductorForLongdo::LongdoDesign]
  public static func fromId(_ id: Swift::String?) -> MapConductorForLongdo::LongdoDesign
  public static func == (a: MapConductorForLongdo::LongdoDesign, b: MapConductorForLongdo::LongdoDesign) -> Swift::Bool
  public typealias Identifier = Swift::String
  public func hash(into hasher: inout Swift::Hasher)
  public var hashValue: Swift::Int {
    get
  }
}
public enum LongdoInitSDK {
  public static let infoPlistKey: Swift::String
  public static var apiKey: Swift::String?
  public static func resolveApiKey(_ explicit: Swift::String? = nil) -> Swift::String?
}
@_Concurrency::MainActor @preconcurrency public struct LongdoMapView : SwiftUICore::View {
  @_Concurrency::MainActor @preconcurrency public init(state: MapConductorForLongdo::LongdoViewState, apiKey: Swift::String? = nil, cameraRestriction: MapConductorFoundation::CameraRestriction? = nil, onMapLoaded: MapConductorFoundation::OnMapLoadedHandler<MapConductorForLongdo::LongdoViewState>? = nil, onMapClick: MapConductorFoundation::OnMapEventHandler? = nil, onMapLongClick: MapConductorFoundation::OnMapEventHandler? = nil, onCameraMoveStart: MapConductorFoundation::OnCameraMoveHandler? = nil, onCameraMove: MapConductorFoundation::OnCameraMoveHandler? = nil, onCameraMoveEnd: MapConductorFoundation::OnCameraMoveHandler? = nil, sdkInitialize: (() -> Swift::Void)? = nil, style: (any MapConductorFoundation::MapViewStyle)? = nil, onStyleDiagnostics: (([Swift::String]) -> Swift::Void)? = nil, @MapConductorSwiftUI::MapViewContentBuilder content: @escaping () -> MapConductorSwiftUI::MapViewContent = { MapViewContent() })
  @_Concurrency::MainActor @preconcurrency public var body: some SwiftUICore::View {
    get
  }
  public typealias Body = @_opaqueReturnTypeOf("$s21MapConductorForLongdo0dA4ViewV4bodyQrvp", 0) __
}
@_hasMissingDesignatedInitializers final public class LongdoActualMarker {
  @objc deinit
}
final public class LongdoViewState : MapConductorFoundation::MapViewState<MapConductorForLongdo::LongdoMapDesignType> {
  final public var mapViewHolder: MapConductorForLongdo::LongdoMapViewHolder? {
    get
  }
  override final public var mapDesignType: MapConductorForLongdo::LongdoMapDesignType {
    get
    set
  }
  public init(id: Swift::String, mapDesignType: MapConductorForLongdo::LongdoMapDesignType = LongdoDesign.Normal, cameraPosition: MapConductorFoundation::MapCameraPosition = .Default, uiSettings: MapConductorFoundation::MapUISettings = MapUISettings())
  convenience public init(mapDesignType: MapConductorForLongdo::LongdoMapDesignType = LongdoDesign.Normal, cameraPosition: MapConductorFoundation::MapCameraPosition = .Default, uiSettings: MapConductorFoundation::MapUISettings = MapUISettings())
  override final public func getMapViewHolder() -> MapConductorFoundation::AnyMapViewHolder?
  @objc deinit
}
@_hasMissingDesignatedInitializers final public class LongdoMapViewHolder : MapConductorFoundation::MapViewHolderProtocol {
  final public let mapView: LongdoMapFramework::LongdoMap
  final public let map: LongdoMapFramework::LongdoMap
  final public func toScreenOffset(position: any MapConductorFoundation::GeoPointProtocol) -> CoreFoundation::CGPoint?
  final public func fromScreenOffset(offset: CoreFoundation::CGPoint) async -> MapConductorFoundation::GeoPoint?
  final public func fromScreenOffsetSync(offset: CoreFoundation::CGPoint) -> MapConductorFoundation::GeoPoint?
  public typealias ActualMap = LongdoMapFramework::LongdoMap
  public typealias ActualMapView = LongdoMapFramework::LongdoMap
  @objc deinit
}
extension MapConductorForLongdo::LongdoMapView : Swift::Sendable {}
