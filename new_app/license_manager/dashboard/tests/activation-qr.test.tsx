import { render, screen, waitFor } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import QRCode from "qrcode";
import { describe, expect, it, vi } from "vitest";

import IssuePage from "@/app/(app)/issue/page";
import { ActivationCodeQr } from "@/components/activation-code-qr";
import {
  ACTIVATION_QR_FILE_NAME,
  QR_ERROR_CORRECTION,
  QR_QUIET_ZONE,
  activationQrPngDataUrl,
  buildActivationQr,
} from "@/lib/activation-qr";
import type { ParseResponse } from "@/lib/types";

import { fakeClient, licenseSummary, renderWithSession } from "./helpers";

/** A realistic signed activation code (payload + 64-byte signature). */
const activationCode = `SMP1.${"A".repeat(64)}.${"B".repeat(103)}`;

/** The largest code the API issues (512 characters in total). */
const largestCode = `SMP1.${"M".repeat(300)}.${"N".repeat(206)}`;

function moduleAt(qr: ReturnType<typeof buildActivationQr>, row: number, col: number) {
  return qr.modules[row * qr.size + col];
}

const parsed: ParseResponse = {
  hw_hash: "b".repeat(64),
  install_id: "install-0002",
  requested_at: "2026-02-28T09:30:00Z",
  fingerprint_display_code: "DDDD-EEEE-FFFF",
  existing_license: null,
  device: null,
};

const issued = {
  created: true,
  license: {
    ...licenseSummary,
    hw_hash: parsed.hw_hash,
    license_id: "lic_new_0001",
    activation_code: activationCode,
  },
  notice: null,
};

describe("activation code QR symbol", () => {
  it("keeps a four-module quiet zone around the symbol", () => {
    const qr = buildActivationQr(activationCode);

    expect(QR_QUIET_ZONE).toBe(4);
    for (let index = 0; index < qr.size; index += 1) {
      for (const edge of [0, 1, 2, 3]) {
        expect(moduleAt(qr, edge, index)).toBe(false);
        expect(moduleAt(qr, index, edge)).toBe(false);
        expect(moduleAt(qr, qr.size - 1 - edge, index)).toBe(false);
        expect(moduleAt(qr, index, qr.size - 1 - edge)).toBe(false);
      }
    }
  });

  it("draws the three finder patterns where a camera looks for them", () => {
    const qr = buildActivationQr(activationCode);
    const origin = QR_QUIET_ZONE;

    // Top-left finder: dark ring, light gap, 3×3 dark core.
    expect(moduleAt(qr, origin, origin)).toBe(true);
    expect(moduleAt(qr, origin + 1, origin + 1)).toBe(false);
    expect(moduleAt(qr, origin + 3, origin + 3)).toBe(true);
    expect(moduleAt(qr, origin + 6, origin + 6)).toBe(true);
    // Top-right and bottom-left finders, against the symbol edges.
    expect(moduleAt(qr, origin, qr.size - 1 - origin)).toBe(true);
    expect(moduleAt(qr, qr.size - 1 - origin, origin)).toBe(true);
  });

  it("grows the symbol for a long code instead of truncating it", () => {
    const short = buildActivationQr(activationCode);
    const long = buildActivationQr(largestCode);

    expect(long.version).toBeGreaterThan(short.version);
    expect(long.size).toBe((long.version * 4 + 17) + QR_QUIET_ZONE * 2);
    expect(long.version).toBeLessThanOrEqual(40);
    // 512 characters still fit the largest QR version a reader supports.
    expect(long.size).toBeLessThanOrEqual(177 + QR_QUIET_ZONE * 2);
  });

  it("carries the exact activation code, with no transformation", () => {
    const qr = buildActivationQr(activationCode);
    const expected = QRCode.create(activationCode, {
      errorCorrectionLevel: QR_ERROR_CORRECTION,
    }).modules;
    const origin = QR_QUIET_ZONE;

    expect(qr.text).toBe(activationCode);
    expect(qr.viewBox).toBe(`0 0 ${qr.size} ${qr.size}`);
    for (let row = 0; row < expected.size; row += 1) {
      for (let col = 0; col < expected.size; col += 1) {
        expect(moduleAt(qr, row + origin, col + origin)).toBe(
          expected.data[row * expected.size + col] === 1,
        );
      }
    }
  });

  it("is deterministic and differs between codes", () => {
    const first = buildActivationQr(activationCode);
    const second = buildActivationQr(activationCode);
    const other = buildActivationQr(`SMP1.${"C".repeat(64)}.${"D".repeat(103)}`);

    expect(second.path).toBe(first.path);
    expect(second.modules).toEqual(first.modules);
    expect(other.path).not.toBe(first.path);
    expect(other.text).toBe(`SMP1.${"C".repeat(64)}.${"D".repeat(103)}`);
  });

  it("refuses an empty code instead of drawing a symbol", () => {
    expect(() => buildActivationQr("")).toThrow();
    expect(() => buildActivationQr("   ")).toThrow();
  });

  it("reports that no PNG can be created without a browser canvas", () => {
    const qr = buildActivationQr(activationCode);

    // jsdom has no 2D context: the export reports the limitation rather
    // than writing an empty file. In a browser the same call returns a
    // 1024-pixel PNG with whole-pixel modules.
    expect(activationQrPngDataUrl(qr)).toBeNull();
    expect(ACTIVATION_QR_FILE_NAME).toBe("KlickPOS_Activation_QR.png");
  });
});

describe("activation code QR in the dashboard", () => {
  it("renders the symbol and its save action beside the code", () => {
    const qr = buildActivationQr(activationCode);
    render(<ActivationCodeQr code={activationCode} />);

    const symbol = screen.getByRole("img", { name: "Activation code QR" });
    expect(symbol).toBeInTheDocument();
    expect(symbol).toHaveAttribute("viewBox", qr.viewBox);
    expect(symbol.querySelector("path")).toHaveAttribute("d", qr.path);
    expect(
      screen.getByRole("button", { name: "Save QR as PNG" }),
    ).toBeInTheDocument();
    expect(screen.getByText(`Version ${qr.version} · ${qr.size - 8} modules`)).toBeInTheDocument();
  });

  it("shows the QR after a license is issued, with the same code", async () => {
    const client = fakeClient({
      parseRequest: vi.fn(async () => parsed),
      issueLicense: vi.fn(async () => issued),
    });
    const user = userEvent.setup();
    renderWithSession(<IssuePage />, { client });

    await user.type(
      screen.getByLabelText("SMPr1 request code"),
      "SMPr1.demo.request",
    );
    await user.click(screen.getByRole("button", { name: "Parse request" }));
    await screen.findByText("No license exists for this fingerprint");
    await user.click(screen.getByRole("button", { name: "Issue lifetime license" }));

    expect(await screen.findByText(/License issued/)).toBeInTheDocument();
    const symbol = screen.getByRole("img", { name: "Activation code QR" });
    expect(symbol.querySelector("path")).toHaveAttribute(
      "d",
      buildActivationQr(activationCode).path,
    );
    expect(
      screen.getByRole("button", { name: "Save QR as PNG" }),
    ).toBeInTheDocument();
    // The existing display and copy option is still there.
    expect(screen.getByText(activationCode)).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Copy code" }));
    await waitFor(async () =>
      expect(await navigator.clipboard.readText()).toBe(activationCode),
    );
  });
});
