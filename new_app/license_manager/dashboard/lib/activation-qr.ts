/**
 * QR symbol for an issued `SMP1.…` activation code.
 *
 * The symbol carries the activation code **exactly** as the API returned it:
 * no URL wrapper, no JSON envelope, no extra license data and no secret.
 * Everything below is pure computation — the modules are built from the
 * string already on screen, so nothing is uploaded and no signing material
 * is involved.
 *
 * The module grid is rendered as SVG by `components/activation-code-qr.tsx`
 * (crisp at any size, and a whole number of pixels per module), and the PNG
 * export rasterizes the same grid, quiet zone included, so a phone camera can
 * lock onto it.
 */
import QRCode from "qrcode";

/** Quiet zone kept around the symbol, in modules (the spec asks for four). */
export const QR_QUIET_ZONE = 4;

/** Error correction level: `M` recovers ~15% of a damaged symbol. */
export const QR_ERROR_CORRECTION = "M" as const;

/** File name offered by "Save QR as PNG". */
export const ACTIVATION_QR_FILE_NAME = "KlickPOS_Activation_QR.png";

/** A QR symbol ready to render or rasterize. */
export interface ActivationQr {
  /** The exact activation code the symbol carries. */
  text: string;
  /** Symbol edge in modules, quiet zone included. */
  size: number;
  /** Row-major modules (quiet zone included); `true` is a dark module. */
  modules: boolean[];
  /** One SVG path painting every dark module. */
  path: string;
  /** SVG `viewBox` covering the whole symbol, e.g. `"0 0 33 33"`. */
  viewBox: string;
  /** QR version of the symbol (1–40). */
  version: number;
}

/**
 * Builds the QR symbol for `text` — the activation code itself.
 *
 * The smallest version that fits the whole payload is selected by the
 * encoder: a long code grows the symbol instead of being truncated. An
 * empty payload throws instead of producing a QR that scans as something
 * else.
 */
export function buildActivationQr(text: string): ActivationQr {
  if (typeof text !== "string" || text.trim().length === 0) {
    throw new Error("an activation code is required to draw a QR symbol");
  }
  const symbol = QRCode.create(text, {
    errorCorrectionLevel: QR_ERROR_CORRECTION,
  });
  const { size: symbolSize, data } = symbol.modules;
  const quiet = QR_QUIET_ZONE;
  const size = symbolSize + quiet * 2;
  const modules: boolean[] = new Array<boolean>(size * size).fill(false);
  const commands: string[] = [];

  for (let row = 0; row < symbolSize; row += 1) {
    for (let col = 0; col < symbolSize; col += 1) {
      if (data[row * symbolSize + col] !== 1) continue;
      const x = col + quiet;
      const y = row + quiet;
      modules[y * size + x] = true;
      commands.push(`M${x} ${y}h1v1h-1z`);
    }
  }

  return {
    text,
    size,
    modules,
    path: commands.join(""),
    viewBox: `0 0 ${size} ${size}`,
    version: symbolSize >= 21 ? (symbolSize - 17) / 4 : 0,
  };
}

/**
 * Rasterizes `qr` as a PNG data URL, 1024 pixels wide by default.
 *
 * Modules are whole pixels (`floor`), so nothing is resampled and the
 * symbol stays crisp. Returns `null` when the environment has no canvas
 * (for example a DOM-less test), so the caller can report the limitation
 * instead of writing an empty file.
 */
export function activationQrPngDataUrl(
  qr: ActivationQr,
  { pixels = 1024 }: { pixels?: number } = {},
): string | null {
  if (typeof document === "undefined") return null;
  const canvas = document.createElement("canvas");
  const scale = Math.max(1, Math.floor(pixels / qr.size));
  canvas.width = qr.size * scale;
  canvas.height = qr.size * scale;
  const context = canvas.getContext("2d");
  if (!context) return null;

  context.fillStyle = "#ffffff";
  context.fillRect(0, 0, canvas.width, canvas.height);
  context.fillStyle = "#000000";
  for (let row = 0; row < qr.size; row += 1) {
    for (let col = 0; col < qr.size; col += 1) {
      if (!qr.modules[row * qr.size + col]) continue;
      context.fillRect(col * scale, row * scale, scale, scale);
    }
  }
  return canvas.toDataURL("image/png");
}
