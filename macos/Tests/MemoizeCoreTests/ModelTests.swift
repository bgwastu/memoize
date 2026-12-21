import Foundation
import Testing
@testable import MemoizeCore

@Test func newNotesArePrivate() {
    #expect(Note().visibility == "PRIVATE")
}

@Test func notePresentation() {
    #expect(NotePresentation.launch(atLogin:true) == .hidden)
    #expect(NotePresentation.launch(atLogin:false) == .editor)
    #expect(NotePresentation.withSidebar.toggled.toggled == .editor)
    let frame = CGRect(x:400,y:20,width:530,height:590)
    let layout = SidebarLayout(frame:frame,screen:CGRect(x:0,y:0,width:1200,height:800))
    #expect(layout.expanded(frame).maxX == frame.maxX)
    #expect(layout.collapsed(layout.expanded(frame)) == frame)
    #expect(SidebarLayout(frame:frame,screen:frame).expansion == 0)
}

@Test func startingListKeepsPreviousTextPlain() {
    #expect(MarkdownAnalysis.parse("Hello\n-").highlights.isEmpty)
    #expect(MarkdownAnalysis.parse("# Hello").highlights.first?.style == .heading)
}
