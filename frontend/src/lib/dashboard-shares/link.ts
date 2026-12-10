// Monta e lê a URL pública de um link de dashboard compartilhado. A URL
// carrega url/key/table do projeto Supabase de origem como query params —
// quem abre /share/:token não tem Configurações salvas nem sessão. Isso não
// expõe nada de novo; ver docs/SECURITY.md#links-de-compartilhamento.
//
// "Não expõe nada de novo" só vale para a chave anon/publishable. Uma chave
// service_role ou sb_secret_ salva nas Configurações ignora o RLS — por isso
// o link se recusa a carregá-la (assertShareableKey).

import { isPlausibleSupabaseKey } from "@/lib/supabase/validate";

export class UnshareableKeyError extends Error {
  constructor() {
    super("A chave configurada não é anon/publishable; ela não pode ir num link público.");
    this.name = "UnshareableKeyError";
  }
}

// Chamar ANTES de criar ou regenerar o share no banco: assim uma chave
// privilegiada nunca vira uma linha de share órfã nem uma URL.
export function assertShareableKey(supabaseAnonKey: string): void {
  if (!isPlausibleSupabaseKey(supabaseAnonKey)) {
    throw new UnshareableKeyError();
  }
}

export interface ShareLinkParams {
  token: string;
  supabaseUrl: string;
  supabaseAnonKey: string;
  eventsTable: string;
}

export function buildShareUrl({ token, supabaseUrl, supabaseAnonKey, eventsTable }: ShareLinkParams): string {
  assertShareableKey(supabaseAnonKey);
  const params = new URLSearchParams({
    url: supabaseUrl,
    key: supabaseAnonKey,
    table: eventsTable,
  });

  return `${window.location.origin}/share/${token}?${params.toString()}`;
}

export interface ParsedShareLink {
  supabaseUrl: string;
  supabaseAnonKey: string;
  eventsTable: string;
}

export function parseShareLinkParams(searchParams: URLSearchParams): ParsedShareLink | null {
  const supabaseUrl = searchParams.get("url");
  const supabaseAnonKey = searchParams.get("key");
  const eventsTable = searchParams.get("table") || "aws_sns";

  if (!supabaseUrl || !supabaseAnonKey) {
    return null;
  }

  return { supabaseUrl, supabaseAnonKey, eventsTable };
}
