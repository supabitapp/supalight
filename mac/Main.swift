import SwiftUI

@main @MainActor enum Main {
    static func main() {
        if Delegate.personal && sl_install_move() { return }
        Supalight.main()
    }
}
