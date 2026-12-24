import SwiftUI
import Observation
@Observable final class M { var on = false }
struct V: View {
  @Bindable var m: M
  @Environment(\.openSettings) private var openSettings
  @AppStorage("k") private var k = 1
  @FocusState private var f: Bool
  @Binding var b: Bool
  var body: some View { Toggle("t", isOn: $m.on) }
}
