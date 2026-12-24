/* ============================================
   PURE MEALS BASKET — main.js
   1. Mobile navbar toggle
   2. Smooth scroll for anchor links
   3. Navbar shrink on scroll
   4. Feedback form Supabase submission
   5. Star rating interactive highlight
   (Ordering now happens in the app at app.puremealsbasket.co.ke)
   ============================================ */

/* Footer copyright year: always show the current year */
(function () {
  var years = document.querySelectorAll('[data-copyright-year]');
  for (var i = 0; i < years.length; i++) years[i].textContent = new Date().getFullYear();
})();

const SUPABASE_URL = 'https://pwzdbuzwblgflpadbfxv.supabase.co';
const SUPABASE_ANON_KEY = 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6InB3emRidXp3YmxnZmxwYWRiZnh2Iiwicm9sZSI6ImFub24iLCJpYXQiOjE3ODUyMDE5ODgsImV4cCI6MjEwMDc3Nzk4OH0.HahdEv-TnS72wSmPCbFPCEDU47j_tqHaQI6gRsrcN14';

const supabaseClient = window.supabase.createClient(SUPABASE_URL, SUPABASE_ANON_KEY);

const PMB_WHATSAPP_NUMBER = '+254737953292';

// Cloudflare Turnstile site key (public). Empty means the bot check is not switched on yet.
const SITE = window.PMB_SITE || {};
const TURNSTILE_SITE_KEY = SITE.turnstileSiteKey || '';

document.addEventListener('DOMContentLoaded', function () {

  /* ---------- Features switched on in js/settings.js ---------- */
  if (SITE.instagramUrl) {
    document.getElementById('footer-instagram').href = SITE.instagramUrl;
    document.getElementById('footer-social').hidden = false;
  }
  if (SITE.testimonials && SITE.testimonials.length) {
    var grid = document.getElementById('testimonials-grid');
    SITE.testimonials.forEach(function (t) {
      var card = document.createElement('article');
      card.className = 'testimonial-card';
      [['testimonial-text', t.text], ['testimonial-name', t.name]].forEach(function (part) {
        var p = document.createElement('p');
        p.className = part[0];
        p.textContent = part[1];
        card.appendChild(p);
      });
      grid.appendChild(card);
    });
    document.getElementById('testimonials').hidden = false;
  }

  /* ---------- 1. Mobile navbar hamburger toggle ---------- */
  var navToggle = document.getElementById('navbar-toggle');
  var navMenu = document.getElementById('navbar-nav');

  if (navToggle && navMenu) {
    navToggle.addEventListener('click', function () {
      var isOpen = navMenu.classList.toggle('open');
      navToggle.classList.toggle('active', isOpen);
      navToggle.setAttribute('aria-expanded', isOpen ? 'true' : 'false');
    });

    navMenu.querySelectorAll('a').forEach(function (link) {
      link.addEventListener('click', function () {
        navMenu.classList.remove('open');
        navToggle.classList.remove('active');
        navToggle.setAttribute('aria-expanded', 'false');
      });
    });
  }

  /* ---------- 2. Smooth scroll for all anchor links ---------- */
  document.querySelectorAll('a[href^="#"]').forEach(function (anchor) {
    anchor.addEventListener('click', function (e) {
      var targetId = anchor.getAttribute('href');
      if (targetId.length < 2) return;
      var target = document.querySelector(targetId);
      if (target) {
        e.preventDefault();
        target.scrollIntoView({ behavior: 'smooth', block: 'start' });
      }
    });
  });

  /* ---------- 3. Navbar shrink class on scroll past 80px ---------- */
  var navbar = document.getElementById('navbar');
  function handleNavbarScroll() {
    if (window.scrollY > 80) {
      navbar.classList.add('scrolled');
    } else {
      navbar.classList.remove('scrolled');
    }
  }
  if (navbar) {
    window.addEventListener('scroll', handleNavbarScroll, { passive: true });
    handleNavbarScroll();
  }

  /* ---------- 4. Feedback form Supabase submission ---------- */
  var feedbackForm = document.getElementById('feedback-form');
  var formMessage = document.getElementById('form-message');

  if (feedbackForm) {
    var botWidget = null;
    if (TURNSTILE_SITE_KEY) {
      var botScript = document.createElement('script');
      botScript.src = 'https://challenges.cloudflare.com/turnstile/v0/api.js?render=explicit';
      botScript.onload = function () {
        botWidget = window.turnstile.render('#bot-check', { sitekey: TURNSTILE_SITE_KEY });
      };
      document.head.appendChild(botScript);
    }

    function showMessage(text, kind) {
      formMessage.textContent = text;
      formMessage.classList.remove('success', 'error');
      formMessage.classList.add(kind);
    }

    // With a site key set, the server checks the visitor before saving. Without one, the direct route is used.
    function sendFeedback(payload) {
      if (!TURNSTILE_SITE_KEY) {
        return supabaseClient.from('feedback').insert([payload]).then(function (result) {
          if (result.error) throw result.error;
        });
      }
      var token = window.turnstile && botWidget !== null ? window.turnstile.getResponse(botWidget) : '';
      if (!token) return Promise.reject({ friendly: 'Please wait for the security check to finish, then send again.' });
      return fetch(SUPABASE_URL + '/functions/v1/pmb-enquiry-gate', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', apikey: SUPABASE_ANON_KEY },
        body: JSON.stringify({ kind: 'feedback', token: token, website: feedbackForm.elements.website.value, payload: payload })
      }).then(function (res) {
        return res.json().then(function (out) {
          window.turnstile.reset(botWidget);
          if (!res.ok || !out.ok) throw { friendly: out.error };
        });
      });
    }

    feedbackForm.addEventListener('submit', function (e) {
      e.preventDefault();

      var submitBtn = feedbackForm.querySelector('.btn-form-submit');
      formMessage.textContent = '';
      formMessage.classList.remove('success', 'error');

      // Hidden field that people never see; anything in it comes from a bot.
      if (feedbackForm.elements.website.value) return;

      var ratingInput = feedbackForm.querySelector('input[name="rating"]:checked');

      var payload = {
        name: document.getElementById('name').value.trim(),
        phone: document.getElementById('phone').value.trim(),
        event_type: document.getElementById('event-type').value,
        experience: document.getElementById('experience').value.trim(),
        star_rating: ratingInput ? Number(ratingInput.value) : null
      };

      if (payload.name.length < 2 || payload.phone.replace(/\D/g, '').length < 9 || !payload.event_type || !payload.experience) {
        showMessage('Please fill in your name, phone number, event type and experience.', 'error');
        return;
      }
      if (/(https?:|www\.|@)/i.test(payload.name)) {
        showMessage('Please enter your name without links or email addresses.', 'error');
        return;
      }
      if (!payload.star_rating) {
        showMessage('Please choose a star rating.', 'error');
        return;
      }

      submitBtn.disabled = true;
      sendFeedback(payload)
        .then(function () {
          showMessage('Asante sana! Thank you for your feedback. We truly appreciate you taking the time to share your experience with us.', 'success');
          feedbackForm.reset();
        })
        .catch(function (err) {
          showMessage((err && err.friendly) || 'Something went wrong. Please try again or contact PMB directly on WhatsApp at ' + PMB_WHATSAPP_NUMBER + '.', 'error');
        })
        .then(function () {
          submitBtn.disabled = false;
        });
    });
  }

  /* ---------- 5. Star rating interactive highlight ---------- */
  var starRating = document.getElementById('star-rating');
  if (starRating) {
    var labels = Array.prototype.slice.call(starRating.querySelectorAll('label'));

    labels.forEach(function (label) {
      label.addEventListener('mouseenter', function () {
        starRating.classList.add('hovered');
        label.classList.add('hovered');
      });
      label.addEventListener('mouseleave', function () {
        starRating.classList.remove('hovered');
        label.classList.remove('hovered');
      });
    });
  }

});

