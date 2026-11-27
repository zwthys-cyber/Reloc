import CoreLocation
import Foundation

public struct LiveLocationTelemetry: Equatable, Sendable {
    public let latitude: Double
    public let longitude: Double
    public let altitude: Double
    public let horizontalAccuracy: Double
    public let isSimulatedBySoftware: Bool?
    public let isProducedByAccessory: Bool?
    public let timestamp: Date

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    var isDeviceFix: Bool {
        horizontalAccuracy >= 0 && CLLocationCoordinate2DIsValid(coordinate)
            && isSimulatedBySoftware != true && isProducedByAccessory != true
    }

    fileprivate init(location: CLLocation) {
        latitude = location.coordinate.latitude
        longitude = location.coordinate.longitude
        altitude = location.altitude
        horizontalAccuracy = location.horizontalAccuracy
        isSimulatedBySoftware = location.sourceInformation?.isSimulatedBySoftware
        isProducedByAccessory = location.sourceInformation?.isProducedByAccessory
        timestamp = location.timestamp
    }
}

/// Lightweight CoreLocation observer used for "fly to current location" and live
/// inspection of iOS CLLocationSourceInformation flags (isSimulatedBySoftware / isProducedByAccessory).
@MainActor
public final class LiveCoreLocationMonitor: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published public private(set) var latest: LiveLocationTelemetry?
    @Published public private(set) var isMonitoring = false
    @Published public private(set) var authorizationStatus: CLAuthorizationStatus = .notDetermined
    @Published public private(set) var accuracyAuthorization: CLAccuracyAuthorization = .fullAccuracy

    private enum OneShotRequest {
        case awaitingAuthorization(CLLocationAccuracy)
        case receivingFix
    }

    private let manager = CLLocationManager()
    private var lastObservedDeviceFix: LiveLocationTelemetry?
    private var oneShotRequest: OneShotRequest?
    private var oneShotCompletion: ((LiveLocationTelemetry?) -> Void)?

    var latestDeviceFix: LiveLocationTelemetry? {
        let systemFix = manager.location.map(LiveLocationTelemetry.init(location:))
        return [lastObservedDeviceFix, systemFix].compactMap { $0 }.filter(\.isDeviceFix).max { $0.timestamp < $1.timestamp }
    }

    public var isReducedAccuracy: Bool {
        (authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse)
            && accuracyAuthorization == .reducedAccuracy
    }

    public override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.distanceFilter = kCLDistanceFilterNone
        manager.activityType = .otherNavigation
        manager.pausesLocationUpdatesAutomatically = false
        authorizationStatus = manager.authorizationStatus
        accuracyAuthorization = manager.accuracyAuthorization
    }

    public func requestAndStart() {
        finishOneShot(with: nil)
        authorizationStatus = manager.authorizationStatus
        accuracyAuthorization = manager.accuracyAuthorization
        if manager.authorizationStatus == .notDetermined {
            manager.requestAlwaysAuthorization()
        }
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.startUpdatingLocation()
        isMonitoring = true
    }

    /// Gently nudges `locationd` to re-evaluate the navigation accuracy tier without dropping
    /// the active CoreLocation subscription (avoids triggering a spurious iAP2 0xFFFC stop).
    public func nudgeForAccessoryLock() {
        authorizationStatus = manager.authorizationStatus
        accuracyAuthorization = manager.accuracyAuthorization
        guard isMonitoring else { return }
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, self.isMonitoring else { return }
            self.manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
            self.manager.startUpdatingLocation()
        }
    }

    public func pulseForAccessoryLock(requestSingleFix: Bool = false) {
        authorizationStatus = manager.authorizationStatus
        accuracyAuthorization = manager.accuracyAuthorization
        manager.stopUpdatingLocation()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.isMonitoring else { return }
            self.manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
            self.manager.startUpdatingLocation()
            if requestSingleFix {
                self.manager.requestLocation()
            }
        }
    }

    public func requestOneShot(
        accuracy: CLLocationAccuracy = kCLLocationAccuracyBestForNavigation,
        completion: ((LiveLocationTelemetry?) -> Void)? = nil
    ) {
        let status = manager.authorizationStatus
        authorizationStatus = status
        accuracyAuthorization = manager.accuracyAuthorization
        if let completion { oneShotCompletion = completion }
        switch status {
        case .notDetermined:
            guard oneShotRequest == nil else { return }
            oneShotRequest = .awaitingAuthorization(accuracy)
            manager.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorizedWhenInUse:
            startOneShot(accuracy: accuracy)
        default:
            finishOneShot(with: nil)
        }
    }

    private func startOneShot(accuracy: CLLocationAccuracy) {
        if case .receivingFix? = oneShotRequest { return }
        oneShotRequest = .receivingFix
        guard !isMonitoring else { return }
        manager.desiredAccuracy = accuracy
        manager.requestLocation()
    }

    private func finishOneShot(with fix: LiveLocationTelemetry?) {
        let completion = oneShotCompletion
        oneShotRequest = nil
        oneShotCompletion = nil
        completion?(fix)
    }

    public func stop() {
        manager.stopUpdatingLocation()
        isMonitoring = false
        finishOneShot(with: nil)
    }

    public nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        let accuracy = manager.accuracyAuthorization
        Task { @MainActor in
            self.authorizationStatus = status
            self.accuracyAuthorization = accuracy
            switch status {
            case .authorizedAlways, .authorizedWhenInUse:
                if self.isMonitoring {
                    self.manager.startUpdatingLocation()
                }
                if case let .awaitingAuthorization(accuracy)? = self.oneShotRequest {
                    self.startOneShot(accuracy: accuracy)
                }
            case .denied, .restricted:
                self.finishOneShot(with: nil)
            default:
                break
            }
        }
    }

    public nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        let snap = LiveLocationTelemetry(location: loc)
        Task { @MainActor in
            if snap.isDeviceFix, self.lastObservedDeviceFix.map({ $0.timestamp <= snap.timestamp }) ?? true {
                self.lastObservedDeviceFix = snap
            }
            self.latest = snap
            self.finishOneShot(with: snap)
        }
    }

    public nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in
            self.finishOneShot(with: nil)
        }
    }
}
