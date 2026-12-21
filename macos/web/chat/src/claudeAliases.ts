// What Claude's bare aliases stand for on this account.
//
// Synara's table (`MODEL_SLUG_ALIASES_BY_PROVIDER`) names the newest model of each family, and
// everything of the page that reads a stored `opus` (the store, the picker, the send) resolves it
// there. The CLI resolves the alias itself, and to an older model where the newest has not reached
// the account, which must then not be sent the newest by name. So the table follows the CLI: the
// backend gives each model it lists with the alias the CLI lists it under (`alias`).
import { MODEL_SLUG_ALIASES_BY_PROVIDER } from "@synara/contracts";
import { normalizeModelSlug, stripClaudeContextWindowSuffix } from "@synara/shared/model";

/** The alias a CLI's row is listed under, without the context window it may name (`opus[1m]`). */
export function bareClaudeAlias(alias: string | undefined): string | null {
  const bare = stripClaudeContextWindowSuffix(alias?.trim().toLowerCase() ?? "");
  return /^[a-z]+$/u.test(bare) ? bare : null;
}

/** Points the aliases at the models the CLI reported under them. True if any now names another. */
export function adoptClaudeAliases(models: unknown): boolean {
  if (!Array.isArray(models)) return false;
  const aliases = MODEL_SLUG_ALIASES_BY_PROVIDER.claudeAgent;
  let changed = false;
  for (const model of models as ReadonlyArray<{ slug?: unknown; alias?: unknown }>) {
    if (typeof model?.slug !== "string" || typeof model.alias !== "string") continue;
    const alias = bareClaudeAlias(model.alias);
    const slug = normalizeModelSlug(stripClaudeContextWindowSuffix(model.slug.trim()), "claudeAgent");
    if (!alias || !slug || slug === alias || aliases[alias] === slug) continue;
    aliases[alias] = slug;
    changed = true;
  }
  return changed;
}
