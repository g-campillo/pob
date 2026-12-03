enum RailVisibility {
    /// Only icons show, and the page sits beside them. A window with no tabs has none to show, so it hides the rail.
    case slim
    /// Wide, over the page, while the pointer or the address field needs it.
    case hover
    /// Wide, with the page beside it.
    case pinned
}

struct RailState: Equatable {
    private(set) var visibility: RailVisibility = .slim
    private(set) var isEditingAddress = false

    /// The whole rail shows, not just the icons.
    var isWide: Bool { visibility != .slim }

    mutating func pointerDwelledOnRail() {
        if visibility == .slim {
            visibility = .hover
        }
    }

    mutating func pointerLeftRail() {
        if visibility == .hover, !isEditingAddress {
            visibility = .slim
        }
    }

    mutating func toggleShortcut() {
        visibility = visibility == .pinned ? .slim : .pinned
        if visibility == .slim {
            isEditingAddress = false
        }
    }

    mutating func beginEditingAddress() {
        isEditingAddress = true
        if visibility == .slim {
            visibility = .hover
        }
    }

    mutating func endEditingAddress(pointerInsideRail: Bool) {
        isEditingAddress = false
        if visibility == .hover, !pointerInsideRail {
            visibility = .slim
        }
    }
}
