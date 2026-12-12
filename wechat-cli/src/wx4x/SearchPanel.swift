// Pure geometry and window identity checks, independent of WeChat or any user data.
import CoreGraphics
import Foundation

struct ChatSurface: Equatable {
    let id: CGWindowID
    let frame: CGRect
    let layer: Int
    let title: String

    static let resultPoint = CGPoint(x:106,y:61)

    static func searchPanel(in panels: [ChatSurface], original: ChatSurface?) -> ChatSurface? {
        guard panels.allSatisfy({ $0.layer == 3 && $0.title.isEmpty }) else { return nil }
        if panels.count == 1 {
            let only = panels[0]
            if let old = original, only.id != old.id || only.frame.origin != old.frame.origin ||
                only.frame.width != old.frame.width { return nil }
            return only
        }
        // On WeChat 4.2 the preview can overlap the *right edge* of the
        // result panel. It must leave the entire left hit region clear.
        guard panels.count == 2, let old = original,
              let primary = panels.first(where: { $0.id == old.id }),
              primary.frame.origin == old.frame.origin, primary.frame.width == old.frame.width,
              let side = panels.first(where: { $0.id != old.id }),
              (-70...40).contains(side.frame.minX - primary.frame.maxX),
              (-20...70).contains(side.frame.minY - primary.frame.minY),
              (200...630).contains(side.frame.width), (110...850).contains(side.frame.height),
              side.frame.minX > primary.frame.minX + resultPoint.x + 45
        else { return nil }
        return primary
    }

}
