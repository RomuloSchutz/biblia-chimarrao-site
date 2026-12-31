import { supabase } from './supabase-browser.js';

const SITE_HOSTS = new Set(['bibliachimarrao.com.br', 'www.bibliachimarrao.com.br']);
const SESSION_KEY = 'bc-site-analytics-session-v1';

function getSessionId() {
  try {
    let id = sessionStorage.getItem(SESSION_KEY);
    if (!id) {
      id = crypto.randomUUID();
      sessionStorage.setItem(SESSION_KEY, id);
    }
    return id;
  } catch {
    return null;
  }
}

export async function trackSiteEvent(eventName, productCode = null, orderId = null) {
  if (typeof window === 'undefined' || !SITE_HOSTS.has(window.location.hostname)) return;
  const sessionId = getSessionId();
  if (!sessionId) return;
  try {
    await supabase.rpc('record_site_analytics_event', {
      p_session_id: sessionId,
      p_event_name: eventName,
      p_page_path: window.location.pathname.slice(0, 240) || '/',
      p_product_code: productCode || null,
      p_order_id: orderId || null
    });
  } catch (error) {
    // Analytics must never block navigation, account creation or checkout.
    console.debug('Site analytics event could not be recorded.', error);
  }
}
