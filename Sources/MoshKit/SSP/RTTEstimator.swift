import Foundation

/// Smoothed round-trip time and the timers derived from it (rules T-1 … T-3: the Mosh paper's
/// TCP-style estimator with a 50 ms floor for the retransmission timeout).
struct RTTEstimator: Sendable, Equatable {
    struct Limits: Sendable, Equatable {
        /// Retransmission timeout before the first sample.
        var initialRTO: UInt64 = 1000
        var minRTO: UInt64 = 50
        var maxRTO: UInt64 = 1000
        var minSendInterval: UInt64 = 20
        var maxSendInterval: UInt64 = 250
    }

    var limits = Limits()
    /// Smoothed RTT in milliseconds; `nil` before the first sample.
    private(set) var srtt: Double?
    private(set) var rttvar: Double = 0

    init(limits: Limits = Limits()) {
        self.limits = limits
    }

    mutating func addSample(milliseconds sample: Double) {
        guard sample >= 0, sample.isFinite else { return }
        guard let srtt = self.srtt else {
            self.srtt = sample
            self.rttvar = sample / 2
            return
        }
        // RFC 6298 §2.3: alpha = 1/8, beta = 1/4; RTTVAR is updated with the old SRTT.
        self.rttvar = 0.75 * self.rttvar + 0.25 * abs(srtt - sample)
        self.srtt = 0.875 * srtt + 0.125 * sample
    }

    /// Forgets every sample: after a pause or on another network path the old round-trip
    /// time says nothing (rule T-11). The next sample starts the estimate afresh.
    mutating func reset() {
        self.srtt = nil
        self.rttvar = 0
    }

    /// Retransmission timeout in milliseconds.
    var rto: UInt64 {
        guard let srtt = self.srtt else { return self.limits.initialRTO }
        let value = (srtt + 4 * self.rttvar).rounded(.up)
        return min(self.limits.maxRTO, max(self.limits.minRTO, UInt64(value)))
    }

    /// Minimum time between two data sends ("frame interval"): half the smoothed RTT.
    var sendInterval: UInt64 {
        guard let srtt = self.srtt else { return self.limits.maxSendInterval }
        let value = (srtt / 2).rounded()
        return min(self.limits.maxSendInterval, max(self.limits.minSendInterval, UInt64(value)))
    }
}
