import { createClient } from '@supabase/supabase-js';

const supabaseUrl = import.meta.env.VITE_SUPABASE_URL?.trim();
const supabaseKey = (
  import.meta.env.VITE_SUPABASE_PUBLISHABLE_KEY ??
  import.meta.env.VITE_SUPABASE_ANON_KEY
)?.trim();

export const isSupabaseConfigured = Boolean(supabaseUrl && supabaseKey);

// Capture the invitation fragment before Supabase Auth initializes PKCE URL
// handling, which may replace the fragment while restoring a session.
if (typeof window !== 'undefined') {
  const invitationHash = new URLSearchParams(window.location.hash.replace(/^#/, ''));
  const invitationToken = invitationHash.get('family_invitation') ?? '';
  if (/^[0-9a-f]{64}$/i.test(invitationToken)) {
    try {
      window.sessionStorage.setItem('calendia-pending-family-invitation', invitationToken.toLowerCase());
    } catch {
      // App.svelte still reads the original URL fragment when storage is unavailable.
    }
  }
}

export const supabase = isSupabaseConfigured
  ? createClient(supabaseUrl!, supabaseKey!, {
      auth: {
        flowType: 'pkce',
        autoRefreshToken: true,
        persistSession: true,
        detectSessionInUrl: true,
      },
    })
  : null;
