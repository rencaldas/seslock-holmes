import { describe, expect, it, vi } from "vitest";
import type { SupabaseClient } from "@supabase/supabase-js";
import { regenerateDashboardShareToken, revokeDashboardShare, ShareNotUpdatedError } from "./queries";

// Mimics supabase-js: update().eq().select() resolves to { data, error }.
function clientReturning(result: { data: unknown; error: unknown }) {
  const select = vi.fn().mockResolvedValue(result);
  const eq = vi.fn().mockReturnValue({ select });
  const update = vi.fn().mockReturnValue({ eq });
  const from = vi.fn().mockReturnValue({ update });
  return { client: { from } as unknown as SupabaseClient, update, select };
}

describe("dashboard share writes", () => {
  it("revokes when the update reaches the row", async () => {
    const { client, select } = clientReturning({ data: [{ id: "s1" }], error: null });

    await expect(revokeDashboardShare(client, "s1")).resolves.toBeUndefined();
    expect(select).toHaveBeenCalledWith("id");
  });

  it("fails the revoke when RLS filtered the update to zero rows", async () => {
    const { client } = clientReturning({ data: [], error: null });

    await expect(revokeDashboardShare(client, "s1")).rejects.toBeInstanceOf(ShareNotUpdatedError);
  });

  it("fails the token regeneration when RLS filtered the update to zero rows", async () => {
    const { client } = clientReturning({ data: [], error: null });

    await expect(regenerateDashboardShareToken(client, "s1", "token")).rejects.toBeInstanceOf(ShareNotUpdatedError);
  });
});
