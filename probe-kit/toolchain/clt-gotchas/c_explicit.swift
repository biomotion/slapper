import SwiftUI
struct V: View {
  private let n = State(initialValue: 0)          // DynamicProperty without attribute syntax
  var body: some View { Button("\(n.wrappedValue)") { n.wrappedValue += 1 }; Stepper("x", value: n.projectedValue) }
}
