// The knowledge folder pass behind KnowledgeService.maybeBuildHub (wave 0, private/knowledge-hub). H implements
// KnowledgeHub (Hub/KnowledgeHub.swift); this forwarder stays as is.
import SlackMeKit

extension BotKnowledge {
  public func maybeBuildHub(secrets: [String]) async { await hub.maybeRun(secrets: secrets) }
}
