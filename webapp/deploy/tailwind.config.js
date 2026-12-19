// The configuration each page used to assign to `tailwind.config` for the
// in-browser compiler, now compiled ahead of time by build-assets.mjs.
// Classes are collected from the whole page source, including class names in
// the inline scripts' template strings.
export default {
  content: {
    relative: true,
    files: ['../index.html', '../docs.html', '../privacy.html'],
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
