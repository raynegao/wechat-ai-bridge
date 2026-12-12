// Build with SearchPanel.swift. No running WeChat, UI or permissions needed.
import CoreGraphics
import Foundation

@main struct MacLayout {
    static func main() {
        func surface(_ id: UInt32, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat,
                     layer: Int = 3, title: String = "") -> ChatSurface {
            ChatSurface(id:id,frame:CGRect(x:x,y:y,width:w,height:h),layer:layer,title:title)
        }
        for (x,y) in [(0,33), (305,80), (-1370,32)] {
            let ax = CGFloat(x) + 48, ay = CGFloat(y) + 35
            let start = surface(12,ax,ay,368,396)
            let current = surface(12,ax,ay,368,196)
            let companion = surface(13,ax+332,ay+17,458,528)
            let wrong = surface(14,ax,ay,368,196)
            let match = ChatSurface.searchPanel
            precondition(match([start],nil) == start)
            precondition(match([current],start) == current)
            precondition(match([current,companion],start) == current)
            precondition(match([companion,current],start) == current)
            precondition(match([current,companion],nil) == nil)
            precondition(match([wrong],start) == nil)
            precondition(match([],start) == nil)
            precondition(match([current,companion,wrong],start) == nil)
            for bad in [surface(13,ax+100,ay+17,458,528),
                        surface(13,ax+332,ay+17,458,528,title:"other"),
                        surface(13,ax+332,ay+17,458,528,layer:21),
                        surface(13,ax+332,ay+270,458,528),
                        surface(13,ax+332,ay+17,75,528),
                        surface(12,ax+332,ay+17,458,528)] {
                precondition(match([current,bad],start) == nil)
            }
            precondition(match([surface(12,ax+1,ay,368,196)],start) == nil)
            precondition(match([surface(12,ax,ay,390,196),companion],start) == nil)
        }
        print("Mac search panel checks passed")
    }
}
