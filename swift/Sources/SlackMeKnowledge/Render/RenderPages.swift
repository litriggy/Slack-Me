// Agent A's part of SlackMeKnowledge (agent D owns the rest of the module): the review site (site.ts) and the local
// PR tours (review-tour.ts) behind Kit's ReviewPages, byte for byte with TS (vectors render-site, render-tour,
// render-locale). Every symbol is inside `Render`, so the two halves of the module never collide.
import Foundation
import SlackMeKit

public enum Render {
  /// Kit's ReviewPages: renderSite (site.ts) and writeTour (review-tour.ts).
  public struct Pages: ReviewPages {
    public let paths: Paths
    public let site: Site.Context
    /// The tour sort's localeCompare collation (Render.collationLocale(env:)).
    public let collation: Locale
    /// git / gh children (the connector env).
    public let childEnv: [String: String]
    public let registry: ChildRegistry?

    public init(paths: Paths, site: Site.Context, collation: Locale, childEnv: [String: String], registry: ChildRegistry? = .shared) {
      self.paths = paths
      self.site = site
      self.collation = collation
      self.childEnv = childEnv
      self.registry = registry
    }

    /// As the bot runs it: the principal from the config (+ APPROVER_NAME), the pack's texts and stripEnv, the
    /// process's local time zone, the collation locale from the environment.
    // The composition root (SlackMeCore BotAssembly) passes the loaded config, BotEnv and the pack's describe.
    public init(paths: Paths, config: Config?, env: BotEnv, pack: PackDescription = .none, timeZone: TimeZone = .current) {
      self.init(
        paths: paths, site: Site.Context(principal: Persona.principal(config, env: env), texts: pack.textMap, timeZone: timeZone),
        collation: collationLocale(env: env.vars), childEnv: ChildEnvs.connector(env: env, stripEnv: pack.stripEnv))
    }

    public func renderSite(_ entries: [SiteEntry], updatedAtMs: Int) -> String {
      Site.render(entries, updatedAtMs: Double(updatedAtMs), context: site)
    }

    public func writeTour(job: ReviewJob, result: ReviewResult, dir: String?, base: String?, clone: String?) async throws -> String {
      try await Tour.write(
        repo: job.repo, number: job.number, result: result, paths: paths, dir: dir, base: base, clone: clone, collation: collation, childEnv: childEnv,
        registry: registry)
    }
  }
}
