import SwiftUI
import WidgetKit

@main
struct RemoteCliWidgetsBundle: WidgetBundle {
  var body: some Widget {
    if #available(iOS 16.2, *) {
      RemoteCliLiveActivityWidget()
    }
  }
}
