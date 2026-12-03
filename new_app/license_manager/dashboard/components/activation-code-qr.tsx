"use client";

import { useMemo, useState } from "react";

import {
  ACTIVATION_QR_FILE_NAME,
  activationQrPngDataUrl,
  buildActivationQr,
  type ActivationQr,
} from "@/lib/activation-qr";
import { IconCheck } from "./icons";
import { Button } from "./ui";

/**
 * The issued `SMP1.…` activation code as a QR symbol.
 *
 * Additive: the code text above it and its copy action stay exactly as
 * they are. The symbol carries the same string — no URL wrapper, no JSON
 * envelope and no extra license data — so the customer can point a phone
 * at this screen (or scan the saved PNG) instead of retyping the code.
 *
 * The symbol is drawn as SVG (a whole number of pixels per module and a
 * four-module quiet zone), and "Save QR as PNG" rasterizes the same
 * module grid at 1024 pixels, which is what a phone camera needs.
 */
export function ActivationCodeQr({ code }: { code: string }) {
  const qr = useMemo<ActivationQr | null>(() => {
    if (!code) return null;
    try {
      return buildActivationQr(code);
    } catch {
      return null;
    }
  }, [code]);
  const [state, setState] = useState<"idle" | "saved" | "failed">("idle");

  if (!qr) return null;

  function save(symbol: ActivationQr) {
    const href = activationQrPngDataUrl(symbol);
    if (!href) {
      setState("failed");
      return;
    }
    const link = document.createElement("a");
    link.href = href;
    link.download = ACTIVATION_QR_FILE_NAME;
    link.rel = "noopener";
    link.click();
    setState("saved");
  }

  return (
    <div className="mt-3 flex flex-col gap-3 sm:flex-row sm:items-start">
      <div className="w-[148px] shrink-0 rounded-lg border border-line bg-white p-2">
        <svg
          viewBox={qr.viewBox}
          role="img"
          aria-label="Activation code QR"
          shapeRendering="crispEdges"
          className="block h-auto w-full"
        >
          <rect x="0" y="0" width={qr.size} height={qr.size} fill="#ffffff" />
          <path d={qr.path} fill="#000000" />
        </svg>
      </div>
      <div className="min-w-0 space-y-2">
        <p className="text-xs leading-relaxed text-muted">
          This QR carries the complete activation code — no link and no extra
          data. Scan it with the till, or save it as PNG and send it to the
          customer.
        </p>
        <div className="flex flex-wrap items-center gap-2">
          <Button
            size="sm"
            variant="secondary"
            onClick={() => save(qr)}
            aria-label="Save QR as PNG"
          >
            {state === "saved" ? <IconCheck size={14} /> : null}
            {state === "saved" ? "PNG saved" : "Save QR as PNG"}
          </Button>
          <span className="text-xs text-muted">
            Version {qr.version} · {qr.size - 8} modules
          </span>
        </div>
        {state === "failed" ? (
          <p className="text-xs leading-relaxed text-danger">
            Could not create the PNG image in this browser. The QR above can be
            scanned directly.
          </p>
        ) : null}
      </div>
    </div>
  );
}
