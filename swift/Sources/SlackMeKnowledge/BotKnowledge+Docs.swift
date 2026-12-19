// The imported-document digest behind KnowledgeService.maybeDigestDocs (wave 0, private/knowledge-hub). D implements
// DocDigest (Docs/DocDigest.swift); this forwarder stays as is.
import SlackMeKit

extension BotKnowledge {
  public func maybeDigestDocs(secrets: [String]) async { await docs.maybeRun(secrets: secrets) }
}
