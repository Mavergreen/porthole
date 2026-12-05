# platform: host-agnostic -- runs in the Linux guest or its build
import importlib.util
import os
from pathlib import Path
import tempfile
import unittest

MODULE = Path(__file__).resolve().parents[4] / "base" / "porthole-print-portal.py"
SPEC = importlib.util.spec_from_file_location("porthole_print_portal", MODULE)
print_portal = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(print_portal)


def two_page_pdf():
    objects = (
        b"<< /Type /Catalog /Pages 2 0 R >>",
        b"<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 5 0 R >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 6 0 R >>",
        b"<< /Length 14 >>\nstream\n0 0 10 10 re f\nendstream",
        b"<< /Length 16 >>\nstream\n10 10 20 20 re f\nendstream",
    )
    pdf = b"%PDF-1.4\n"
    offsets = []
    for number, body in enumerate(objects, 1):
        offsets.append(len(pdf))
        pdf += f"{number} 0 obj\n".encode() + body + b"\nendobj\n"
    xref = len(pdf)
    pdf += f"xref\n0 {len(objects) + 1}\n0000000000 65535 f \n".encode()
    pdf += b"".join(f"{offset:010d} 00000 n \n".encode() for offset in offsets)
    return pdf + f"trailer\n<< /Size 7 /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n".encode()


class PrintPortalContract(unittest.TestCase):
    owner = (":1.3", ":1.5", "app")
    reply = {
        "request_id": "1" * 32, "prepare_id": "2" * 32, "outcome": "accepted",
        "settings": {"print-pages": "ranges", "page-ranges": "1", "n-copies": "3",
                     "collate": "true", "printer": "Mac printer"},
        "page_setup": {"Name": "na_letter", "Width": 215.9, "Height": 279.4},
    }

    def test_native_range_renderer_copies_and_single_use(self):
        tokens = print_portal.PrintTokens()
        result = tokens.accept(self.owner, "1" * 32, self.reply)
        self.assertEqual(result["settings"]["print-pages"], "ranges")
        self.assertEqual(result["settings"]["page-ranges"], "1")
        self.assertEqual(result["settings"]["n-copies"], "1")
        self.assertEqual(result["settings"]["collate"], "false")
        self.assertEqual(result["page-setup"]["Width"], 215.9)
        token = result["token"]
        self.assertIsNone(tokens.consume((":1.3", ":1.6", "app"), token))
        self.assertEqual(tokens.consume(self.owner, token), "2" * 32)
        self.assertIsNone(tokens.consume(self.owner, token))

    def test_cancel_expiry_loss_and_different_printer(self):
        now = [0]
        tokens = print_portal.PrintTokens(clock=lambda: now[0])
        self.assertIsNone(tokens.accept(self.owner, "1" * 32, {"outcome": "cancelled"}))
        other = {**self.reply, "prepare_id": "3" * 32,
                 "settings": {**self.reply["settings"], "printer": "Other printer"}}
        a = tokens.accept(self.owner, "1" * 32, self.reply)
        b = tokens.accept((":1.3", ":1.6", "app"), "1" * 32, other)
        self.assertEqual(b["settings"]["printer"], "Other printer")
        tokens.owner_lost(":1.5")
        self.assertIsNone(tokens.consume(self.owner, a["token"]))
        now[0] += print_portal.TOKEN_LIFETIME + 1
        self.assertIsNone(tokens.consume((":1.3", ":1.6", "app"), b["token"]))

    def test_pdf_snapshot_is_bounded_and_does_not_move_fd(self):
        pdf = two_page_pdf()
        with tempfile.TemporaryFile() as file:
            file.write(pdf)
            file.seek(17)
            self.assertTrue(print_portal.is_pdf(file.fileno()))
            self.assertEqual(file.tell(), 17)
            file.truncate(print_portal.MAX_PDF + 1)
            self.assertFalse(print_portal.is_pdf(file.fileno()))
        read, write = os.pipe()
        try:
            self.assertFalse(print_portal.is_pdf(read))
        finally:
            os.close(read)
            os.close(write)

    def test_unsupported_requests_decline_before_dispatch(self):
        request = print_portal.prepare_request("1" * 32, "x11:1234", "Test",
                                              {"print-pages": "ranges", "page-ranges": "1"},
                                              {"Width": 215.9, "Height": 279.4}, {"modal": True})
        self.assertEqual(request["scope"], "window")
        self.assertEqual(request["owner"], "x11:1234")
        self.assertEqual(request["settings"]["page-ranges"], "1")
        for settings, options in [
            ({"print-pages": "selection"}, {}),
            ({"page-ranges": "second"}, {}),
            ({}, {"modal": False}),
            ({}, {"supported_output_file_formats": ["ps"]}),
            ({"output-uri": "file:///tmp/x.pdf"}, {}),
            ({"duplex": "vertical"}, {}),
            ({"use-color": "false"}, {}),
            ({"orientation": "reverse_portrait"}, {}),
            ({"print-pages": "ranges", "page-ranges": "1,3"}, {}),
        ]:
            with self.subTest(settings=settings, options=options), self.assertRaises(ValueError):
                print_portal.prepare_request("1" * 32, "", "Test", settings, {}, options)


if __name__ == "__main__":
    unittest.main()
