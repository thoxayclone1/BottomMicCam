import CoreMotion
import Foundation

/// Live gyroscope/gravity horizon level monitor for perfectly straight handheld Vlog shots.
@MainActor
final class HorizonLevelMonitor: ObservableObject {
    @Published var tiltDegrees: Double = 0.0
    @Published var isLevel: Bool = true

    private let motionManager = CMMotionManager()
    private var isRunning = false

    func start() {
        guard !isRunning, motionManager.isDeviceMotionAvailable else { return }
        isRunning = true
        motionManager.deviceMotionUpdateInterval = 1.0 / 30.0
        motionManager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let self, let g = motion?.gravity else { return }
            // Ignore when phone is pointing straight down/up at floor/ceiling
            if abs(g.z) > 0.85 {
                self.isLevel = false
                return
            }
            // Angle in degrees relative to nearest 90-degree horizon (works in Portrait & Landscape)
            let rawDeg = atan2(g.x, -g.y) * 180.0 / Double.pi
            let nearest90 = (rawDeg / 90.0).rounded() * 90.0
            let delta = rawDeg - nearest90
            // Smooth lightly to avoid jitter
            self.tiltDegrees = self.tiltDegrees * 0.65 + delta * 0.35
            self.isLevel = abs(self.tiltDegrees) <= 1.2
        }
    }

    func stop() {
        guard isRunning else { return }
        motionManager.stopDeviceMotionUpdates()
        isRunning = false
    }
}
