import SwiftUI

/// Use `@ViewState` instead of `@State`. In current SDKs `@State` is a macro
/// whose plugin ships only with Xcode, so it does not compile with the
/// Command Line Tools; this alias reaches the plain property wrapper.
typealias ViewState = SwiftUI.State
