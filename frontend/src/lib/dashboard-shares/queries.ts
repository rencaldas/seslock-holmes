// CRUD de dashboard_shares — sempre via supabase-js direto (nunca via /api):
// ao contrário de report_schedules, esta tabela nunca permitiu escrita do
// papel anon em nenhum projeto (migration 20260802120000). Ver
// docs/ARCHITECTURE.md#fluxo-de-dados-postgres-como-fonte-da-verdade.

import type { SupabaseClient } from "@supabase/supabase-js";
import { DASHBOARD_SHARES_TABLE, type CreateDashboardShareInput, type DashboardShare } from "@/lib/dashboard-shares/types";
import { hashShareToken } from "@/lib/dashboard-shares/token";

export class ShareNotUpdatedError extends Error {
  constructor() {
    super("O link não foi alterado: ele não existe mais ou você não tem permissão para alterá-lo.");
    this.name = "ShareNotUpdatedError";
  }
}

const SHARE_COLUMNS =
  "id, label, events_table, filters, include_recent_activity, created_at, expires_at, revoked_at, last_accessed_at";

interface ShareRow {
  id: string;
  label: string | null;
  events_table: string;
  filters: DashboardShare["filters"];
  include_recent_activity: boolean;
  created_at: string;
  expires_at: string | null;
  revoked_at: string | null;
  last_accessed_at: string | null;
}

function rowToShare(row: ShareRow): DashboardShare {
  return {
    id: row.id,
    label: row.label,
    eventsTable: row.events_table,
    filters: row.filters,
    includeRecentActivity: row.include_recent_activity,
    createdAt: row.created_at,
    expiresAt: row.expires_at,
    revokedAt: row.revoked_at,
    lastAccessedAt: row.last_accessed_at,
  };
}

// 42P01 = undefined_table — ver docs/ARCHITECTURE.md#referência-códigos-de-erro-do-postgrestpostgresql.
const UNDEFINED_TABLE_ERROR_CODE = "42P01";

export async function checkDashboardSharesConfigured(client: SupabaseClient): Promise<boolean> {
  const { error } = await client.from(DASHBOARD_SHARES_TABLE).select("id").limit(1);
  if (error) {
    if (error.code === UNDEFINED_TABLE_ERROR_CODE) {
      return false;
    }
    throw error;
  }
  return true;
}

export async function listDashboardShares(client: SupabaseClient): Promise<DashboardShare[]> {
  const { data, error } = await client
    .from(DASHBOARD_SHARES_TABLE)
    .select(SHARE_COLUMNS)
    .order("created_at", { ascending: false });

  if (error) throw error;
  return ((data ?? []) as ShareRow[]).map(rowToShare);
}

export async function createDashboardShare(
  client: SupabaseClient,
  input: CreateDashboardShareInput,
): Promise<DashboardShare> {
  const tokenHash = await hashShareToken(input.token);

  const { data, error } = await client
    .from(DASHBOARD_SHARES_TABLE)
    .insert({
      token_hash: tokenHash,
      label: input.label || null,
      events_table: input.eventsTable,
      filters: input.filters,
      include_recent_activity: input.includeRecentActivity,
      expires_at: input.expiresAt,
    })
    .select(SHARE_COLUMNS)
    .single();

  if (error) throw error;
  // O audit log das escritas desta tabela é gravado pelo banco (trigger
  // dashboard_shares_audit, migration 20261210120000).
  return rowToShare(data as ShareRow);
}

export async function revokeDashboardShare(client: SupabaseClient, id: string): Promise<void> {
  const { data, error } = await client
    .from(DASHBOARD_SHARES_TABLE)
    .update({ revoked_at: new Date().toISOString() })
    .eq("id", id)
    .select("id");

  if (error) throw error;
  // O RLS filtra um UPDATE sem permissão para 0 linhas SEM erro: sem esta
  // checagem a tela diria "revogado" e o link antigo continuaria valendo.
  if (!data || data.length === 0) throw new ShareNotUpdatedError();
}

// Gera um token novo para a mesma linha e invalida o antigo de propósito —
// ver docs/SECURITY.md#links-de-compartilhamento.
export async function regenerateDashboardShareToken(client: SupabaseClient, id: string, token: string): Promise<void> {
  const tokenHash = await hashShareToken(token);

  const { data, error } = await client
    .from(DASHBOARD_SHARES_TABLE)
    .update({ token_hash: tokenHash })
    .eq("id", id)
    .select("id");

  if (error) throw error;
  if (!data || data.length === 0) throw new ShareNotUpdatedError();
}
