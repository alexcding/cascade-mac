import { stripClaudeContextWindowSuffix } from "@synara/shared/model";

/** The alias a CLI's row is listed under, without the context window it may name (`opus[1m]`). */
export function bareClaudeAlias(alias: string | undefined): string | null {
  const bare = stripClaudeContextWindowSuffix(alias?.trim().toLowerCase() ?? "");
  return /^[a-z]+$/u.test(bare) ? bare : null;
}
