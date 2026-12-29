import AppKit
import SwiftUI
import YawnCore

/// An agent's own sign, as large as the text beside it. It only names the agent, always has its original shape, and belongs to its
/// owner. Black signs are white in dark mode, as their owners do it too.
struct WakeAgentSign: View {
    let agent: WakePlatform
    @Environment(\.textScale) private var u
    @Environment(\.colorScheme) private var scheme

    /// Grok Bot's picture is sharp at exactly this size.
    static let size = 18.0

    var body: some View {
        let side = Self.size * u
        Group {
            switch agent {
            case .claude: Sign(path: AgentLogo.claude).fill(AgentLogo.orange)
            case .chatgpt: Sign(path: AgentLogo.chatGPT).fill(Sky(scheme).text)
            case .grok: Image(nsImage: Self.grokBot).resizable().renderingMode(.template).interpolation(.high).foregroundStyle(Sky(scheme).text)
            }
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)      // the name is beside it
    }

    private struct Sign: Shape {
        let path: Path
        nonisolated func path(in rect: CGRect) -> Path {
            let box = path.boundingRect, scale = min(rect.width / box.width, rect.height / box.height)
            return path.applying(.init(translationX: -box.midX, y: -box.midY).concatenating(.init(scaleX: scale, y: scale))
                .concatenating(.init(translationX: rect.midX, y: rect.midY)))
        }
    }

    /// The sign that Grok Bot's app has in the menu bar, 36 pixels wide. There is no larger one without the square around it.
    static let grokBot = NSImage(data: Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAACQAAAAkCAYAAADhAJiYAAAABmJLR0QA/wD/AP+gvaeTAAAB70lEQVRYhdXYP2sUQRjH8Y9BMBdyEjCNXhcrGwstBN+AZTr7ewNWNhG0tbCxSCCFiPgKgqVa2YmllRctT9uQiFGDnsXuupNj19ud3WPPHzzFzT3Ps98ZZp75w4LpTIPYZVzCAKtp21eM8Rnfm6FVUx9DjDCZYaPUtz8PkFVsV4Aos235KDbWJk4awGR2kuaK1hJ2WwB5gNt4k/7eTXPXhtlrAWaCW0HO52nbXl2oNkYms09YT/Oew1v5SFXSZsRHX+EpvpT8/1I+Ipcl5WGiwpxaVX8C3wviLygvCXcCvy35RP/n6otZ2lemclzHjwK/Q1xMfZYlxTMrCYXqR8BMcL8g11aJ75PA51nQXlg8h5FAP3FjKtdZvCvxf4ireB+0DYuAqmwHZfYBK1P5ruF3xfjRNEyvAUxmjws6+bFGfC8M3GgB6BduBjnX8a1G/AZ5bRgU9K6ulvACdyVz4vV0r2doQDL5YK0FIJI69Cgydo2ITW7eyoAOOqVIdEAONO4QJNOY/Ezdk6yILrWC42yEjrHfIcx+ynBKsVtHG/Z36wivQX3JjtyFzuOI08v+CDsdwOxkMEWKOaA1sZkHNOKOsLFW+VrU5iG/zCof8mn3GlRkta9BGdQ8RirqohhqYa7SoRbqsSHU3J9j/vsHq7nrD7E1DQGJ9dGpAAAAAElFTkSuQmCC")!)!
}
