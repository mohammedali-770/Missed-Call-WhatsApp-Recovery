/**
 * WhatsApp Cloud API template sending: pure helpers (Web APIs only, testable).
 *
 * Copied from the SMA repo's sender (mohammedali-770/SMA,
 * supabase/functions/_shared/whatsapp.ts: buildOtpTemplateMessage,
 * sanitizeProviderResponse; whatsappSend.ts: the Graph POST). This project runs
 * on its own Supabase project and cannot import SMA code at runtime, so the
 * same request shape and the same response sanitizing are reproduced here.
 * Keep them recognisably the same.
 *
 * NEVER logs or stores the access token: only the request body (which holds no
 * credential) and a sanitized response are kept.
 */

export interface TemplateInput {
  toE164: string;            // +9665XXXXXXXX
  templateName: string;
  langCode: string;          // e.g. 'ar'
  /** Dynamic suffix for the template's URL button, or null for a static button. */
  urlButtonParam: string | null;
}

/** Graph API body for a template message. Same envelope as SMA's OTP sender. */
export function buildTemplateMessage(input: TemplateInput): Record<string, unknown> {
  const template: Record<string, unknown> = {
    name: input.templateName,
    language: { code: input.langCode },
  };
  if (input.urlButtonParam) {
    template.components = [{
      type: 'button', sub_type: 'url', index: '0',
      parameters: [{ type: 'text', text: input.urlButtonParam }],
    }];
  }
  return {
    messaging_product: 'whatsapp',
    recipient_type: 'individual',
    to: input.toE164.replace(/^\+/, ''),
    type: 'template',
    template,
  };
}

/** `{id}` in the configured URL parameter becomes the missed_calls id. */
export function renderUrlParam(param: string | null, missedCallId: number): string | null {
  if (!param) return null;
  return param.split('{id}').join(String(missedCallId));
}

export interface SanitizedProviderResponse {
  message_id: string | null;
  error_code: string | null;
  error_message: string | null;
}

/** Verbatim port of SMA's sanitizeProviderResponse. */
export function sanitizeProviderResponse(resp: unknown): SanitizedProviderResponse {
  // deno-lint-ignore no-explicit-any
  const r = (resp ?? {}) as Record<string, any>;
  const messageId = Array.isArray(r.messages) && r.messages[0]?.id ? String(r.messages[0].id) : null;
  // deno-lint-ignore no-explicit-any
  const err = r.error && typeof r.error === 'object' ? r.error as Record<string, any> : null;
  return {
    message_id: messageId,
    error_code: err && (err.code ?? err.type) != null ? String(err.code ?? err.type) : null,
    error_message: err && err.message ? String(err.message).slice(0, 300) : null,
  };
}

export type SendOutcome = 'sent' | 'retryable_error' | 'permanent_error' | 'ambiguous';

/**
 * Meta error codes that mean "not processed, try later". Everything else is
 * permanent: retrying will not change the answer (e.g. 131026 undeliverable,
 * 131049 per-user marketing limit, 132001 template missing, 190 bad token).
 * Source: Meta Cloud API error codes reference.
 */
export const TRANSIENT_META_CODES = new Set(['1', '2', '4', '80007', '130429', '131000', '131016', '133004']);

/**
 * Classify a COMPLETED HTTP exchange. A request that never got a response (timeout,
 * dropped connection) is NOT classified here: it is 'ambiguous' by definition,
 * because Meta may have accepted the message.
 */
export function classifySendResponse(httpStatus: number, s: SanitizedProviderResponse): SendOutcome {
  if (httpStatus >= 200 && httpStatus < 300) {
    // 2xx without a message id: we cannot prove it was not sent, so never retry.
    return s.message_id ? 'sent' : 'ambiguous';
  }
  if (httpStatus === 429 || httpStatus >= 500) return 'retryable_error';
  if (s.error_code && TRANSIENT_META_CODES.has(s.error_code)) return 'retryable_error';
  return 'permanent_error';
}
