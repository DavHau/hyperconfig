// Read by next/font at build time instead of fonts.googleapis.com
// (NEXT_FONT_GOOGLE_MOCKED_RESPONSES, ./default.nix): the one family
// upstream's _app.tsx asks for, latin subset, a variable font.
const url =
  "https://fonts.googleapis.com/css2?family=Plus+Jakarta+Sans:wght@400;500;600;700;800&display=swap";
const face = (weight) => `/* latin */
@font-face {
  font-family: 'Plus Jakarta Sans';
  font-style: normal;
  font-weight: ${weight};
  font-display: swap;
  src: url(@font@) format('woff2');
  unicode-range: U+0000-00FF, U+0131, U+0152-0153, U+02BB-02BC, U+02C6, U+02DA, U+02DC, U+0304, U+0308, U+0329, U+2000-206F, U+20AC, U+2122, U+2191, U+2193, U+2212, U+2215, U+FEFF, U+FFFD;
}`;
module.exports = { [url]: [400, 500, 600, 700, 800].map(face).join("\n") };
