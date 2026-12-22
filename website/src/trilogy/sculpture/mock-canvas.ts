/**
 * A 2D context that draws nothing, for tests that run the sculptures without a canvas. It measures text as
 * 12 units a character and hands each word drawn, with its font, to `onText`.
 */
export function makeMockCtx(onText?: (text: string, font: string) => void) {
  const ctx = {
    canvas: { width: 1920, height: 1080 },
    font: '',
    textAlign: 'left',
    textBaseline: 'middle',
    globalAlpha: 1,
    globalCompositeOperation: 'source-over',
    fillStyle: '',
    strokeStyle: '',
    lineWidth: 1,
    lineCap: 'butt',
    lineJoin: 'round',
    letterSpacing: '0em',
    setTransform() {},
    translate() {},
    scale() {},
    rotate() {},
    clearRect() {},
    save() {},
    restore() {},
    beginPath() {},
    closePath() {},
    moveTo() {},
    lineTo() {},
    bezierCurveTo() {},
    quadraticCurveTo() {},
    arc() {},
    ellipse() {},
    rect() {},
    roundRect() {},
    clip() {},
    stroke() {},
    fill() {},
    fillRect() {},
    strokeRect() {},
    setLineDash() {},
    strokeText() {},
    fillText(text: string) {
      onText?.(text, ctx.font);
    },
    measureText(s: string) {
      return { width: s.length * 12 };
    },
    createLinearGradient() {
      return { addColorStop() {} };
    },
    drawImage() {},
  } as unknown as CanvasRenderingContext2D;
  return ctx;
}
