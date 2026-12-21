import Foundation

public enum NotePresentation: Sendable {
    case hidden, editor, withSidebar

    public static func launch(atLogin: Bool, background: Bool = false) -> Self {
        atLogin || background ? .hidden : .editor
    }

    public var toggled: Self { self == .hidden ? .editor : .hidden }
}

/// Keep the editor in place when the expanded panel fits. Otherwise use an overlay.
public struct SidebarLayout: Sendable {
    public static let width: CGFloat = 310
    public let expansion: CGFloat
    private let shift: CGFloat

    public init(frame: CGRect, screen: CGRect, fullscreen: Bool = false) {
        expansion = !fullscreen && frame.width + Self.width <= screen.width ? Self.width : 0
        shift = min(expansion,max(0,frame.minX - screen.minX))
    }
    public func expanded(_ frame: CGRect) -> CGRect {
        CGRect(x:frame.minX - shift,y:frame.minY,width:frame.width + expansion,height:frame.height)
    }
    public func collapsed(_ frame: CGRect) -> CGRect {
        CGRect(x:frame.minX + shift,y:frame.minY,width:frame.width - expansion,height:frame.height)
    }
}
