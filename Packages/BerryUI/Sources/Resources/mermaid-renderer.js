'use strict';

// Configuration keys a diagram cannot change from its own `%%{init}%%`
// directive or frontmatter `config:`. Mermaid drops every key listed in
// `secure` from those
// (https://github.com/mermaid-js/mermaid/blob/mermaid%4011.17.2/packages/mermaid/src/docs/config/directives.md).
// Its default list covers the security level and the size limits; the rest
// are added because the app chooses them: the theme follows the app's light
// or dark appearance, labels stay SVG text so the PDF matches the SVG, the
// layout stays the bundled dagre, and `dompurifyConfig` and `themeCSS` would
// let a diagram loosen the sanitizer or write its own style sheet.
const lockedKeys = [
  'secure', 'securityLevel', 'startOnLoad', 'maxTextSize', 'maxEdges', 'suppressErrorRendering',
  'theme', 'themeVariables', 'themeCSS', 'darkMode', 'look', 'layout', 'htmlLabels',
  'fontFamily', 'altFontFamily', 'dompurifyConfig', 'handDrawnSeed', 'elk',
];

// The width of the element Mermaid draws into. Most diagram types size
// themselves from their content, but a gantt chart takes the width of the
// element around it, and an empty element sized to its content has none.
// About the width of a chat reply, so a chart drawn here reads at its own
// size there.
const layoutWidth = 800;

// Mermaid replaces a source longer than `maxTextSize` with a flowchart that
// says so and draws that, which would read as a drawn diagram here; the
// renderer reports it as a failure instead.
const maxTextSize = 50000;

function configFor(dark) {
  return {
    startOnLoad: false,
    securityLevel: 'strict',
    theme: dark ? 'dark' : 'default',
    look: 'classic',
    layout: 'dagre',
    htmlLabels: false,
    flowchart: { htmlLabels: false },
    suppressErrorRendering: true,
    maxTextSize,
    maxEdges: 500,
    secure: lockedKeys,
  };
}

// Draws `source` into #diagram and returns the SVG, its size in CSS pixels
// and the diagram type, or `{ error }` with Mermaid's message. The drawing
// keeps its natural size unless a side is longer than `options.maxSide`; then
// the whole drawing is scaled down to fit, so nothing is cut off. The host
// turns the drawn area into a PDF afterwards.
window.berryRender = async (source, options) => {
  const host = document.getElementById('diagram');
  host.replaceChildren();
  if (source.length > maxTextSize) {
    return { error: `Maximum text size in diagram exceeded: ${source.length} characters, at most ${maxTextSize}.` };
  }
  try {
    mermaid.initialize(configFor(options.dark === true));
    const parsed = await mermaid.parse(source);
    const node = document.createElement('div');
    // Mermaid reads the diagram from the element's markup and decodes its
    // entities, so the source goes in as text and never becomes markup.
    node.textContent = source;
    node.style.width = `${layoutWidth}px`;
    host.appendChild(node);
    await mermaid.run({ nodes: [node] });
    const svg = node.querySelector('svg');
    if (!svg) return { error: 'Mermaid drew no diagram.' };
    // Mermaid sets `width="100%"` and a `max-width` from the layout; the
    // viewBox is the size the layout produced, so the SVG is pinned to it.
    const box = svg.viewBox && svg.viewBox.baseVal;
    let width = box && box.width;
    let height = box && box.height;
    if (!(width > 0 && height > 0)) {
      const rect = svg.getBoundingClientRect();
      width = rect.width;
      height = rect.height;
    }
    const maxSide = options.maxSide > 0 ? options.maxSide : Infinity;
    const scale = Math.min(1, maxSide / width, maxSide / height);
    width = Math.min(maxSide, Math.ceil(width * scale));
    height = Math.min(maxSide, Math.ceil(height * scale));
    svg.setAttribute('width', String(width));
    svg.setAttribute('height', String(height));
    svg.style.maxWidth = 'none';
    return { svg: svg.outerHTML, width, height, type: parsed.diagramType };
  } catch (e) {
    host.replaceChildren();
    return { error: String((e && e.message) || e) };
  }
};
