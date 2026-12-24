// Public configuration. The publishable key is designed to be public; every permission is enforced by the database.
window.PMB_CONFIG = {
  url: 'https://pwzdbuzwblgflpadbfxv.supabase.co',
  key: 'sb_publishable_gveibXWUTlxr8-NjKC2VmQ__tB9IJKF',
  whatsapp: '254737953292',
  siteUrl: 'https://www.puremealsbasket.co.ke',
  hours: 'Monday to Saturday, 8am to 5pm',
  // Switches. false hides the feature on the customer screens.
  features: {
    customerAccounts: true,   // sign in, sign up and "My account"
    regularOrders: true       // weekly, fortnightly and monthly repeat orders
  },
  appHost: 'app.puremealsbasket.co.ke',
  teamHost: 'team.puremealsbasket.co.ke',
  splitTeam: true,
  // Cloudflare Turnstile site key (public). Empty means the bot check is not switched on yet.
  turnstileSiteKey: '0x4AAAAAAG_s8a-NU8T1UqWy'
};
