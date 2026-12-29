import Foundation

#if canImport(ActivityKit)
import ActivityKit

@available(iOS 16.2, *)
public struct RemoteCliActivityAttributes: ActivityAttributes {
  public struct LaneSnapshot: Codable, Hashable, Identifiable {
    public var id: String { "\(serverId):\(sessionId)" }
    public let serverId: String
    public let sessionId: String
    public let title: String
    public let project: String
    public let cli: String
    public let phase: String
    public let deepLink: String
    public let startedAtEpochSeconds: Double?
    public let detail: String?

    public init(
      serverId: String,
      sessionId: String,
      title: String,
      project: String,
      cli: String,
      phase: String,
      deepLink: String,
      startedAtEpochSeconds: Double?,
      detail: String?
    ) {
      self.serverId = serverId
      self.sessionId = sessionId
      self.title = title
      self.project = project
      self.cli = cli
      self.phase = phase
      self.deepLink = deepLink
      self.startedAtEpochSeconds = startedAtEpochSeconds
      self.detail = detail
    }
  }

  public struct ContentState: Codable, Hashable {
    public let running: Int
    public let waiting: Int
    public let errored: Int
    public let doneRecently: Int
    public let connectionState: String
    public let headline: String
    public let primaryDeepLink: String
    public let lanes: [LaneSnapshot]

    public init(
      running: Int,
      waiting: Int,
      errored: Int,
      doneRecently: Int,
      connectionState: String,
      headline: String,
      primaryDeepLink: String,
      lanes: [LaneSnapshot]
    ) {
      self.running = running
      self.waiting = waiting
      self.errored = errored
      self.doneRecently = doneRecently
      self.connectionState = connectionState
      self.headline = headline
      self.primaryDeepLink = primaryDeepLink
      self.lanes = lanes
    }
  }

  public init() {}
}
#endif
