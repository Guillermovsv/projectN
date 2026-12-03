import SwiftUI

/// SwiftUI's `State`, under a name of our own: use `@ViewState` where you'd write `@State`.
///
/// In the macOS 27 SDK `@State` is also a macro, and its compiler plugin only ships with Xcode. With just the Command
/// Line Tools (what build.sh and the in-app updater need) every `@State` fails to build: "plugin for module
/// 'SwiftUIMacros' not found".
typealias ViewState<Value> = SwiftUI.State<Value>
