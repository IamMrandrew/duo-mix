import Foundation

struct MixerIdentity: Equatable, Sendable {
    let name: String
    let serial: String?
}

enum MixerMix: Hashable, Identifiable {
    case main, aux(Int)

    var id: Self { self }
}

struct MixerChannel: Identifiable, Equatable {
    let id: Int
    var name: String
    /// Normalized fader travel. Each driver handles its own console's wire units.
    var level: Double
    var isMuted: Bool
    /// Known per-mix sends in normalized fader units, keyed by the desk's one-based mix number.
    var sends: [Int: Double] = [:]
}

enum MixerEvent {
    case snapshot([MixerChannel])
    case level(channel: Int, value: Double)
    case sendLevel(mix: Int, channel: Int, value: Double)
    case mixNames([Int: String])
    case linkedMixes([Int: Int])
    case mute(channel: Int, muted: Bool)
    case name(channel: Int, name: String)
    /// One input-meter frame in dB. A silent input reads -infinity.
    /// A missing channel has no reading in this frame.
    case meters([Int: Double])
    case failure(String)
}

@MainActor
protocol MixerDriver: AnyObject {
    var onEvent: ((MixerEvent) -> Void)? { get set }
    /// Identity supplied by the same subscription as the current snapshot.
    var mixerIdentity: MixerIdentity? { get }
    func start()
    func stop()
    func setLevel(_ value: Double, channel: Int)
    func setSendLevel(_ value: Double, channel: Int, mix: Int)
    func setMute(_ muted: Bool, channel: Int)
}

extension MixerDriver {
    var mixerIdentity: MixerIdentity? { nil }
}

enum MixerStatus: Equatable {
    case demo, connecting, live
    case offline(String)
}

@MainActor
final class DemoDriver: MixerDriver {
    var onEvent: ((MixerEvent) -> Void)?
    private var channels: [MixerChannel]
    private var meterTask: Task<Void, Never>?

    init() {
        let names = ["Kick", "Snare", "Hi-Hat", "Rack Tom", "Floor Tom", "Overheads",
                     "Bass DI", "Guitar", "Keys L", "Keys R", "Lead Vox", "Backing Vox"]
        let levels = [0.72, 0.63, 0.46, 0.54, 0.48, 0.61, 0.69, 0.58, 0.62, 0.62, 0.76, 0.59]
        channels = (1...32).map { id in
            let named = id <= names.count
            var sends = [Int: Double]()
            for mix in 1...16 {
                sends[mix] = named ? Double((id * 13 + mix * 7) % 65) / 100 : 0
            }
            return MixerChannel(id: id, name: named ? names[id - 1] : "Input \(id)",
                                level: named ? levels[id - 1] : 0, isMuted: !named, sends: sends)
        }
    }

    func start() {
        stop()
        onEvent?(.snapshot(channels))
        meterTask = Task { [weak self] in
            var time = 0.0
            while !Task.isCancelled {
                guard self != nil else { return }
                var levels = [Int: Double]()
                for id in 1...12 {
                    let phase = time * (3.5 + Double(id % 5) * 0.31) + Double(id)
                    let pulse = pow(max(0, cos(phase)), 3)
                    levels[id] = -32 + 25 * pulse + 3 * sin(phase * 0.61)
                }
                for id in 13...32 { levels[id] = -.infinity }
                self?.onEvent?(.meters(levels))
                time += 0.1
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
        }
    }

    func stop() {
        meterTask?.cancel()
        meterTask = nil
    }

    deinit { meterTask?.cancel() }

    func setLevel(_ value: Double, channel: Int) {
        guard let index = channels.firstIndex(where: { $0.id == channel }) else { return }
        channels[index].level = value
        onEvent?(.level(channel: channel, value: value))
    }

    func setSendLevel(_ value: Double, channel: Int, mix: Int) {
        guard let index = channels.firstIndex(where: { $0.id == channel }),
              channels[index].sends[mix] != nil else { return }
        channels[index].sends[mix] = value
        onEvent?(.sendLevel(mix: mix, channel: channel, value: value))
    }

    func setMute(_ muted: Bool, channel: Int) {
        guard let index = channels.firstIndex(where: { $0.id == channel }) else { return }
        channels[index].isMuted = muted
        onEvent?(.mute(channel: channel, muted: muted))
    }
}
