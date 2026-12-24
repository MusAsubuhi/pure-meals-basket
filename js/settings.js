/* Pure Meals Basket website switches.
   Change a value here, commit, and the site updates. Never put a password or secret key in this file:
   everything here is public. */
window.PMB_SITE = {
  // Cloudflare Turnstile SITE key (public). Empty = bot check off.
  // Set the server secret in Supabase first, then paste the same site key in the ordering app's js/config.js.
  turnstileSiteKey: '0x4AAAAAAG_s8a-NU8T1UqWy',

  // Instagram profile shown in the footer. Empty = hidden.
  instagramUrl: 'https://www.instagram.com/puremealsbasket_ke/',

  // Real client words only, and only with the client's permission. Empty = section hidden.
  // Example shape: { text: 'what they said', name: 'who, which event' }
  testimonials: []
};
