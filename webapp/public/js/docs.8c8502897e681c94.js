function syncThemeUI() {
  const isDark = document.documentElement.classList.contains('dark');
  const icon = document.getElementById('themeIcon');
  const label = document.getElementById('themeLabel');
  const meta = document.querySelector('meta[name="theme-color"]');
  if (icon) icon.textContent = isDark ? '☀︎' : '☾';
  if (label) label.textContent = isDark ? 'Light' : 'Dark';
  if (meta) meta.setAttribute('content', isDark ? '#05070B' : '#F4F6FA');
}

function applyTheme(theme) {
  if (theme === 'light') {
    document.documentElement.classList.remove('dark');
    localStorage.setItem('berry_theme', 'light');
  } else {
    document.documentElement.classList.add('dark');
    localStorage.setItem('berry_theme', 'dark');
  }
  syncThemeUI();
}

function toggleTheme() {
  const next = document.documentElement.classList.contains('dark') ? 'light' : 'dark';
  applyTheme(next);
}

function copyCode(btn) {
  const text = btn.getAttribute('data-copy') || '';
  if (!text) return;
  if (navigator.clipboard && navigator.clipboard.writeText) {
    navigator.clipboard.writeText(text).then(function() {
      const prev = btn.textContent;
      btn.textContent = 'Copied';
      setTimeout(function() { btn.textContent = prev; }, 1600);
    });
  }
}

document.addEventListener('DOMContentLoaded', function() {
  syncThemeUI();
  document.getElementById('themeToggleBtn').addEventListener('click', toggleTheme);
  document.querySelectorAll('[data-copy]').forEach(function(btn) {
    btn.addEventListener('click', function() { copyCode(btn); });
  });

  // Mobile TOC drawer
  const mobileBtn = document.getElementById('mobileTocBtn');
  const mobileDrawer = document.getElementById('mobileTocDrawer');
  if (mobileBtn && mobileDrawer) {
    mobileBtn.addEventListener('click', function() {
      mobileDrawer.classList.toggle('hidden');
    });
    mobileDrawer.querySelectorAll('.mobile-doc-link').forEach(function(link) {
      link.addEventListener('click', function() {
        mobileDrawer.classList.add('hidden');
      });
    });
  }

  // Filter documentation sections via desktop or mobile input
  const desktopSearch = document.getElementById('docSearch');
  const mobileSearch = document.getElementById('mobileDocSearch');
  const sections = Array.from(document.querySelectorAll('.doc-section'));

  function filterSections(query) {
    const q = (query || '').trim().toLowerCase();
    sections.forEach(function(sec) {
      if (!q) {
        sec.style.display = '';
        return;
      }
      const matched = sec.textContent.toLowerCase().includes(q);
      sec.style.display = matched ? '' : 'none';
    });
  }

  if (desktopSearch) {
    desktopSearch.addEventListener('input', function(e) {
      if (mobileSearch) mobileSearch.value = e.target.value;
      filterSections(e.target.value);
    });
  }
  if (mobileSearch) {
    mobileSearch.addEventListener('input', function(e) {
      if (desktopSearch) desktopSearch.value = e.target.value;
      filterSections(e.target.value);
    });
  }

  // Keyboard shortcut: Cmd+K focuses search
  document.addEventListener('keydown', function(e) {
    if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'k') {
      e.preventDefault();
      if (desktopSearch && desktopSearch.offsetParent !== null) {
        desktopSearch.focus();
        desktopSearch.select();
      } else if (mobileDrawer && mobileSearch) {
        mobileDrawer.classList.remove('hidden');
        mobileSearch.focus();
      }
    }
  });

  // ScrollSpy active TOC highlight
  const tocLinks = Array.from(document.querySelectorAll('aside .doc-link'));
  const linkMap = new Map();
  tocLinks.forEach(function(link) {
    const href = link.getAttribute('href');
    if (href && href.startsWith('#')) {
      linkMap.set(href.slice(1), link);
    }
  });

  if ('IntersectionObserver' in window && sections.length > 0) {
    const observer = new IntersectionObserver(function(entries) {
      entries.forEach(function(entry) {
        if (entry.isIntersecting) {
          tocLinks.forEach(function(l) { l.classList.remove('active-doc-link'); });
          const active = linkMap.get(entry.target.id);
          if (active) active.classList.add('active-doc-link');
        }
      });
    }, { rootMargin: '-18% 0px -68% 0px', threshold: 0.01 });

    sections.forEach(function(sec) { observer.observe(sec); });
  }
});
