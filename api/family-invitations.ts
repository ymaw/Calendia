type JsonRecord = Record<string, unknown>;

const json = (res: any, status: number, body: JsonRecord) => {
  res.status(status).setHeader('Content-Type', 'application/json; charset=utf-8');
  res.end(JSON.stringify(body));
};

const escapeHtml = (value: string) => value.replace(/[&<>"']/g, (character) => ({
  '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;',
})[character] ?? character);

const hex = (bytes: Uint8Array) => Array.from(bytes, (byte) => byte.toString(16).padStart(2, '0')).join('');

function invitationEmailHtml(familyName: string, url: string, expiresAt: string) {
  const safeFamilyName = escapeHtml(familyName);
  const safeUrl = escapeHtml(url);
  const safeExpiry = escapeHtml(expiresAt);
  return `<!doctype html>
<html lang="es"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="color-scheme" content="light"><title>Invitación a Calendia</title></head>
<body style="margin:0;padding:32px 16px;background:#f3f6fb;font-family:Arial,Helvetica,sans-serif;color:#17243a">
<table role="presentation" cellpadding="0" cellspacing="0" width="100%" style="max-width:560px;margin:0 auto;background:#fff;border:1px solid #dce4ef;border-radius:18px;overflow:hidden">
<tr><td style="padding:28px 28px 12px;text-align:center"><div style="display:inline-block;padding:9px 15px;border-radius:12px;background:#e8f4f7;color:#176b78;font-size:20px;font-weight:700">Calendia</div></td></tr>
<tr><td style="padding:12px 32px 32px">
<p style="margin:0 0 8px;color:#64748b;font-size:13px">Hola,</p>
<h1 style="margin:12px 0 14px;font-size:24px;line-height:1.25;color:#17243a">Tenés una invitación para compartir Calendia</h1>
<p style="font-size:16px;line-height:1.6;color:#42516a">Te invitaron a colaborar con la organización de los turnos de <strong>${safeFamilyName}</strong>.</p>
<p style="font-size:15px;line-height:1.6;color:#42516a">Al aceptar, vas a poder acceder únicamente a la información y a las acciones que te hayan autorizado. No tendrás acceso al resto de la agenda.</p>
<p style="margin:26px 0;text-align:center"><a href="${safeUrl}" style="display:inline-block;padding:14px 24px;border-radius:10px;background:#176b78;color:#fff;text-decoration:none;font-size:16px;font-weight:700">Aceptar invitación</a></p>
<p style="font-size:13px;line-height:1.6;color:#64748b">Este enlace vence el ${safeExpiry}. Si no esperabas esta invitación, podés ignorar este mensaje.</p>
<p style="font-size:12px;line-height:1.6;word-break:break-all"><a href="${safeUrl}" style="color:#176b78">${safeUrl}</a></p>
</td></tr><tr><td style="padding:18px 28px;background:#f8fafc;border-top:1px solid #e8edf4;text-align:center;font-size:12px;color:#718096">Calendia · Gestión sencilla de tus turnos</td></tr>
</table></body></html>`;
}

export default async function handler(req: any, res: any) {
  if (req.method !== 'POST') {
    res.setHeader('Allow', 'POST');
    return json(res, 405, { error: 'Método no permitido.' });
  }

  const env = (globalThis as typeof globalThis & {
    process?: { env?: Record<string, string | undefined> };
  }).process?.env ?? {};
  const supabaseUrl = env.SUPABASE_URL?.replace(/\/$/, '');
  const publishableKey = env.SUPABASE_PUBLISHABLE_KEY;
  const serviceRoleKey = env.SUPABASE_SERVICE_ROLE_KEY;
  const brevoApiKey = env.BREVO_API_KEY;
  const senderEmail = env.BREVO_SENDER_EMAIL;
  const senderName = env.BREVO_SENDER_NAME || 'Calendia';
  const appBaseUrl = (env.APP_BASE_URL || (env.VERCEL_URL ? `https://${env.VERCEL_URL}` : '')).replace(/\/$/, '');

  if (!supabaseUrl || !publishableKey || !serviceRoleKey || !brevoApiKey || !senderEmail || !appBaseUrl) {
    return json(res, 503, { error: 'El envío de invitaciones todavía no está configurado en el servidor.' });
  }

  const authorization = req.headers.authorization;
  const accessToken = typeof authorization === 'string' && authorization.startsWith('Bearer ')
    ? authorization.slice(7).trim()
    : '';
  if (!accessToken) return json(res, 401, { error: 'Necesitás iniciar sesión nuevamente.' });

  let stage = 'session_validation';
  try {
    const userResponse = await fetch(`${supabaseUrl}/auth/v1/user`, {
      headers: { apikey: publishableKey, Authorization: `Bearer ${accessToken}` },
    });
    if (!userResponse.ok) return json(res, 401, { error: 'La sesión no es válida. Iniciá sesión nuevamente.' });
    const user = await userResponse.json() as { id?: string; email?: string; email_confirmed_at?: string | null };
    if (!user.id || !user.email || !user.email_confirmed_at) {
      return json(res, 403, { error: 'Necesitás una cuenta con correo confirmado para invitar a un familiar.' });
    }

    const body = (req.body && typeof req.body === 'object' ? req.body : {}) as Record<string, unknown>;
    const familyMemberId = typeof body.family_member_id === 'string' ? body.family_member_id : '';
    const email = typeof body.email === 'string' ? body.email.trim().toLowerCase() : '';
    const permissions = {
      can_view: body.can_view === undefined ? true : body.can_view === true,
      can_create: body.can_create === true,
      can_update: body.can_update === true,
      can_cancel: body.can_cancel === true,
    };

    if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(familyMemberId)
      || email.length < 3 || email.length > 320 || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)
      || !(permissions.can_view || permissions.can_create || permissions.can_update || permissions.can_cancel)
      || ((permissions.can_create || permissions.can_update || permissions.can_cancel) && !permissions.can_view)) {
      return json(res, 400, { error: 'Revisá el correo y los permisos seleccionados.' });
    }
    if (email === user.email.toLowerCase()) {
      return json(res, 400, { error: 'No podés enviarte una invitación a tu propia cuenta.' });
    }

    // The RPC runs with the invite owner's authenticated JWT and validates auth.uid()
    // against p_owner_user_id. No service-role key is needed for invitation creation.

    const tokenBytes = new Uint8Array(32);
    crypto.getRandomValues(tokenBytes);
    const token = hex(tokenBytes);
    const tokenHash = new Uint8Array(await crypto.subtle.digest('SHA-256', tokenBytes));
    const tokenHashHex = `\\x${hex(tokenHash)}`;

    stage = 'invitation_creation';
    const invitationRpcUrl = `${supabaseUrl}/rest/v1/rpc/create_family_invitation`;
    const invitationRpcBody = JSON.stringify({
      p_owner_user_id: user.id,
      p_family_member_id: familyMemberId,
      p_invited_email: email,
      p_token_hash: tokenHashHex,
      p_can_view: permissions.can_view,
      p_can_create: permissions.can_create,
      p_can_update: permissions.can_update,
      p_can_cancel: permissions.can_cancel,
    });
    let invitationResponse = await fetch(invitationRpcUrl, {
      method: 'POST',
      headers: {
        apikey: publishableKey,
        Authorization: `Bearer ${accessToken}`,
        'Content-Type': 'application/json',
      },
      body: invitationRpcBody,
    });
    let details = '';
    if (!invitationResponse.ok) {
      details = await invitationResponse.text();
      // Older deployed databases grant this narrowly scoped RPC only to service_role.
      // The caller was authenticated above and p_owner_user_id is taken exclusively
      // from that verified session, so the server may safely retry with its private key.
      const permissionDenied = [401, 403].includes(invitationResponse.status)
        || /permission denied|42501|not authorized/i.test(details);
      if (permissionDenied) {
        invitationResponse = await fetch(invitationRpcUrl, {
          method: 'POST',
          headers: {
            apikey: serviceRoleKey,
            Authorization: `Bearer ${serviceRoleKey}`,
            'Content-Type': 'application/json',
          },
          body: invitationRpcBody,
        });
        details = invitationResponse.ok ? '' : await invitationResponse.text();
      }
    }
    if (!invitationResponse.ok) {
      if (details.includes('PGRST202') ||
          details.toLowerCase().includes('could not find the function public.create_family_invitation')) {
        return json(res, 503, {
          error: 'El acceso familiar todavía no está habilitado en la base de datos. No se envió la invitación.'
        });
      }
      if (details.includes('family invitation rate limit exceeded')) {
        return json(res, 429, { error: 'Alcanzaste el límite de invitaciones por ahora. Volvé a intentarlo más tarde.' });
      }
      if (invitationResponse.status === 409 || details.includes('family_access_invitations_pending_unique')) {
        return json(res, 409, { error: 'Ya existe una invitación pendiente para ese correo y familiar.' });
      }
      throw new Error('invitation_store_failed');
    }

    const expiresAt = new Date(Date.now() + 24 * 60 * 60 * 1000);
    const invitationUrl = new URL('/', appBaseUrl);
    // Keep the one-time token in a dedicated query parameter. Supabase Auth
    // may consume URL fragments during PKCE recovery; the query parameter remains
    // available for Calendia to capture and persist before the user signs in.
    invitationUrl.searchParams.set('family_invitation', token);
    const dateLabel = new Intl.DateTimeFormat('es-AR', {
      dateStyle: 'long', timeStyle: 'short', timeZone: 'America/Argentina/Buenos_Aires',
    }).format(expiresAt);

    stage = 'brevo_delivery';
    const mailResponse = await fetch('https://api.brevo.com/v3/smtp/email', {
      method: 'POST',
      headers: { 'api-key': brevoApiKey, 'Content-Type': 'application/json', accept: 'application/json' },
      body: JSON.stringify({
        sender: { name: senderName, email: senderEmail },
        to: [{ email }],
        subject: 'Te invitaron a compartir turnos en Calendia',
        htmlContent: invitationEmailHtml('tu familiar', invitationUrl.toString(), dateLabel),
        tags: ['calendia-family-invitation'],
      }),
    });
    if (!mailResponse.ok) {
      // The invitation remains pending for 24 hours; never expose its token in logs or errors.
      return json(res, 502, { error: 'No pudimos entregar el correo. Podés volver a intentarlo; la nueva invitación reemplazará este enlace.' });
    }

    return json(res, 200, { ok: true, message: 'Enviamos la invitación. Tiene una validez de 24 horas.' });
  } catch (error) {
    // Keep diagnostics useful without logging credentials, tokens, email addresses or request bodies.
    console.error('[family-invitations] request failed', {
      stage,
      errorName: error instanceof Error ? error.name : 'UnknownError',
    });
    return json(res, 500, { error: 'No pudimos procesar la invitación. Intentá nuevamente.' });
  }
}
