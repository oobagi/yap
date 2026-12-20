import Foundation

// MARK: - Inbound (Electron → Sidecar, stdin)

struct IPCMessage: Decodable {
    let type: String

    // state
    let state: String?
    let handsFree: Bool?
    let paused: Bool?
    let elapsed: Double?

    // levels
    let level: Float?
    let bars: [Float]?

    // error
    let message: String?

    // permission
    let title: String?
    let actionLabel: String?
    let visible: Bool?

    // onboarding
    let step: String?
    let text: String?
    let hotkeyLabel: String?

    // onboardingPress
    let pressed: Bool?

    // config
    let gradientEnabled: Bool?
    let alwaysVisible: Bool?
    let appearanceMode: String?
    let holdForDrag: Bool?

    // transcript (live text from a streaming model)
    let committed: String?
    let tentative: String?

    #if DEBUG
    // heldExpand (demo script only): card to open, counted from the newest,
    // and how far its text is scrolled
    let index: Int?
    let offset: Double?
    #endif
}

// MARK: - Outbound (Sidecar → Electron, stdout)

struct IPCEvent: Encodable {
    let event: String
    /// Only for held_paste: the card's full text. Omitted when nil.
    var text: String? = nil
}

func sendEvent(_ name: String, text: String? = nil) {
    let event = IPCEvent(event: name, text: text)
    guard let data = try? JSONEncoder().encode(event),
          let json = String(data: data, encoding: .utf8) else { return }
    // stdout, newline-delimited
    print(json)
    fflush(stdout)
}
