// The configuration each page used to assign to `tailwind.config` for the
// in-browser compiler, now compiled ahead of time by build-assets.mjs.
// Classes are collected from the whole source of every page in webapp/ and of
// the site's own scripts, whose template strings hold class names that appear
// in no page.
export default {
  content: {
    relative: true,
    files: ['../*.html', '../public/js/*.js'],
  },
  darkMode: 'class',
  theme: {
    extend: {
      fontFamily: {
        sans: ['Inter', '-apple-system', 'BlinkMacSystemFont', 'sans-serif'],
        display: ['"Plus Jakarta Sans"', '-apple-system', 'sans-serif'],
        mono: ['"JetBrains Mono"', 'ui-monospace', 'SFMono-Regular', 'monospace'],
      },
    },
  },
};
