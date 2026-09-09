import type { Command } from "commander";

import type { HeadrssApiClient } from "../../api-client.js";
import { requireEnv } from "../../config.js";
import { printJson } from "../../utils.js";

export function registerAdminContentCommands(
  parent: Command,
  client: HeadrssApiClient,
): void {
  const content = parent
    .command("content")
    .description("External article content migration");

  content
    .command("backfill")
    .description("Copy legacy D1 article content to external storage")
    .action(async () => {
      printJson(
        await client.backfillExternalContent(requireEnv("ADMIN_API_KEY")),
      );
    });

  content
    .command("compact")
    .description("Remove verified external article content from D1")
    .action(async () => {
      printJson(
        await client.compactExternalContent(requireEnv("ADMIN_API_KEY")),
      );
    });

  content
    .command("deduplicate-subscription")
    .argument("<subscription-id>", "Subscription to merge and remove")
    .description(
      "Move item state to matching subscribed feeds, then remove a duplicate subscription",
    )
    .action(async (subscriptionId: string) => {
      const parsedId = Number.parseInt(subscriptionId, 10);
      if (!Number.isSafeInteger(parsedId) || parsedId <= 0) {
        throw new Error("subscription-id must be a positive integer");
      }
      printJson(
        await client.deduplicateSubscription(
          requireEnv("ADMIN_API_KEY"),
          parsedId,
        ),
      );
    });
}
