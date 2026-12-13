"""Only synthetic local files and XML. Never launches WeChat or opens a document."""

import concurrent.futures
import errno
import hashlib
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from attachments import (
    FILE_TYPE,
    MAX_UPLOAD,
    Cache,
    Reference,
    parse_reference,
    safe_name,
    upload_summary,
)


class AttachmentTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.cache = self.root / "media/file"
        self.month = self.cache / "2026-03"
        self.month.mkdir(parents=True)
        self.out = self.root / "另存 #1"
        self.name = "方案 & 进度.v2.pptx"
        self.data = b"abc"
        self.ref = Reference(self.name, 3, hashlib.md5(self.data).hexdigest())
        self.original = self.month / self.name
        self.xml = (f"<appmsg><type>6</type><title><![CDATA[{self.name}]]></title>"
                    f"<appattach><totallen>3</totallen></appattach><md5>{self.ref.md5}</md5></appmsg>")

    def test_download_checks_capacity_and_symlinks_before_ui(self):
        cache = Cache([self.cache])
        cache.check_download(self.ref, self.cache, self.out)
        self.assertFalse(self.out.exists())
        with self.assertRaisesRegex(ValueError, "destination_is_wechat_cache"):
            cache.check_download(self.ref, self.cache, self.month)
        with patch("attachments.shutil.disk_usage") as disk:
            disk.return_value.free = 8 * 1024 * 1024 + self.ref.size
            with self.assertRaisesRegex(ValueError, "insufficient_disk_space"):
                cache.check_download(self.ref, self.cache, self.out)
        self.out.symlink_to(self.root, target_is_directory=True)
        with self.assertRaisesRegex(ValueError, "unsafe_download_directory"):
            cache.check_download(self.ref, self.cache, self.out / "another")
        self.assertFalse((self.root / "another").exists())

    def test_strict_xml_and_group_prefix(self):
        self.assertEqual(parse_reference("demo:\n<msg>" + self.xml + "</msg>", FILE_TYPE), self.ref)
        self.assertEqual(parse_reference(self.xml, 49), self.ref)
        self.assertEqual(parse_reference(self.xml.replace(f"<![CDATA[{self.name}]]>",
                                                          self.name.replace("&", "&amp;")), 49), self.ref)
        self.assertIsNone(parse_reference(self.xml.replace(self.ref.md5, ""), 49).summary()["md5"])
        for bad in (self.xml.replace("6</type>", "5</type>"), self.xml.replace("3</totallen>", "0</totallen>"),
                    "<!DOCTYPE a>" + self.xml, self.xml.replace(self.name, "../demo.pdf"),
                    self.xml.replace(self.ref.md5, "invalid"), self.xml.replace("<type>", "<type>6</type><type>"),
                    "<appmsg><type>57</type><refermsg>" + self.xml + "</refermsg></appmsg>", "<incomplete>"):
            with self.assertRaises(ValueError):
                parse_reference(bad, FILE_TYPE)
        with self.assertRaises(ValueError):
            parse_reference(self.xml, 1)

    def test_unsafe_attachment_names(self):
        for bad in (".env", ".", "..", "a/b", "a\\b", "A:B", "file\u202etxt", "a\u0000", "a\nb",
                    " a.txt", "a.txt ", "啊" * 90):
            with self.assertRaises(ValueError):
                safe_name(bad)
        self.assertEqual(safe_name("cafe\u0301.附件"), "café.附件")

    def test_only_exact_or_numbered_name_size_and_hash_qualify(self):
        self.original.write_bytes(b"xyz")
        self.original.with_name(self.name + ".bak").write_bytes(self.data)
        self.original.with_name("方案 & 进度.v2-other.pptx").write_bytes(self.data)
        self.assertEqual(Cache([self.cache]).export(self.ref, self.out)["error"], "file_digest_mismatch")
        self.assertFalse(self.out.exists())
        older = self.cache / "2026-01"
        older.mkdir()
        (older / "方案 & 进度.v2 (2).pptx").write_bytes(self.data)
        result = Cache([self.cache]).export(self.ref, self.out)
        self.assertEqual(Path(result["path"]).read_bytes(), self.data)
        self.assertEqual(result["saved_name"], self.name)
        self.assertTrue(result["verified"])

    def test_growing_file_is_waited_for_without_polling_the_ui(self):
        self.original.write_bytes(b"a")
        cache = Cache([self.cache])
        self.assertEqual(cache.export(self.ref, self.out)["error"], "file_size_mismatch")
        with patch("attachments.time.sleep", side_effect=lambda _: self.original.write_bytes(self.data)) as wait:
            result = cache.export(self.ref, self.out, wait_seconds=5)
        wait.assert_called_once()
        self.assertTrue(result["saved"])

    def test_missing_and_unverifiable_files_create_no_output(self):
        cache = Cache([self.cache])
        self.assertEqual(cache.export(self.ref, self.out)["error"], "not_downloaded")
        self.original.write_bytes(self.data)
        for digest in ("", "0" * 32):
            result = cache.export(Reference(self.name, len(self.data), digest), self.out, 5)
            self.assertEqual(result["error"], "file_digest_missing")
        self.assertFalse(self.out.exists())

    def test_preserve_original_existing_output_and_reuse_only_identical_bytes(self):
        self.original.write_bytes(self.data)
        self.original.chmod(0o755)
        self.out.mkdir()
        (self.out / self.name).write_bytes(b"old")
        first = Cache([self.cache]).export(self.ref, self.out)
        again = Cache([self.cache]).export(self.ref, self.out)
        self.assertFalse(first["reused"])
        self.assertTrue(again["reused"])
        self.assertEqual(first["path"], again["path"])
        self.assertEqual(first["sha256"], hashlib.sha256(self.data).hexdigest())
        self.assertEqual(stat.S_IMODE(Path(first["path"]).stat().st_mode), 0o600)
        self.assertFalse(Path(first["path"]).samefile(self.original))
        self.assertEqual(self.original.read_bytes(), self.data)
        self.assertEqual((self.out / self.name).read_bytes(), b"old")
        self.assertEqual(len(list(self.out.iterdir())), 2)

    def test_symlinks_and_partial_copies_never_published(self):
        outside = self.root / "unrelated"
        outside.write_bytes(self.data)
        self.original.symlink_to(outside)
        self.assertFalse(Cache([self.cache]).export(self.ref, self.out)["saved"])
        self.original.unlink()
        self.original.write_bytes(self.data)
        self.out.symlink_to(self.month, target_is_directory=True)
        with self.assertRaises(ValueError):
            Cache([self.cache]).export(self.ref, self.out)
        self.out.unlink()
        self.out.symlink_to(self.root, target_is_directory=True)
        with self.assertRaises(OSError):
            Cache([self.cache]).export(self.ref, self.out)
        self.out.unlink()
        self.out.mkdir()
        (self.out / self.name).symlink_to(outside)
        result = Cache([self.cache]).export(self.ref, self.out)
        self.assertNotEqual(result["saved_name"], self.name)
        self.assertFalse(Path(result["path"]).is_symlink())
        before = set(self.out.iterdir())
        with self.assertRaises(OSError), patch("attachments.os.fsync", side_effect=OSError(errno.ENOSPC, "disk")):
            Cache([self.cache]).export(self.ref, self.out)
        self.assertEqual(before, set(self.out.iterdir()))

    def test_month_root_and_parent_symlink_are_ignored(self):
        self.original.write_bytes(self.data)
        alias = self.root / "alias"
        alias.symlink_to(self.root / "media", target_is_directory=True)
        self.assertFalse(Cache([alias / "file"]).export(self.ref, self.out)["saved"])
        actual = self.root / "different"
        self.month.rename(actual)
        self.month.symlink_to(actual, target_is_directory=True)
        self.assertFalse(Cache([self.cache]).export(self.ref, self.out)["saved"])

    def test_renamed_source_rejected_between_lookup_and_copy(self):
        self.original.write_bytes(self.data)
        cache = Cache([self.cache])
        item, _ = cache.find(self.ref)
        self.original.rename(self.month / "previous")
        self.original.write_bytes(b"xyz")
        with self.assertRaises(ValueError), item.open():
            self.fail("replaced source accepted")

    def test_concurrent_downloads_publish_once(self):
        self.original.write_bytes(self.data)
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
            results = list(pool.map(lambda _: Cache([self.cache]).export(self.ref, self.out), range(8)))
        self.assertEqual(len({r["path"] for r in results}), 1)
        self.assertEqual(sum(not r["reused"] for r in results), 1)
        self.assertEqual((self.out / self.name).read_bytes(), self.data)
        self.assertEqual(list(self.out.iterdir()), [self.out / self.name])

    @unittest.skipUnless(sys.platform == "darwin", "Gatekeeper tag")
    def test_mac_quarantine_survives_copy(self):
        self.original.write_bytes(self.data)
        tag = "0083;65000000;Example;"
        subprocess.run(["/usr/bin/xattr", "-w", "com.apple.quarantine", tag, str(self.original)], check=True)
        result = Cache([self.cache]).export(self.ref, self.out)
        preserved = subprocess.check_output(["/usr/bin/xattr", "-p", "com.apple.quarantine", result["path"]])
        self.assertEqual(preserved.decode().strip(), tag)

    def test_upload_summary_rejects_nonfiles_empty_oversize_and_symlink(self):
        self.original.write_bytes(self.data)
        self.assertEqual(upload_summary(str(self.original))["sha256"], hashlib.sha256(self.data).hexdigest())
        link = self.root / "link"
        link.symlink_to(self.original)
        fifo = self.root / "pipe"
        os.mkfifo(fifo)
        empty = self.root / "empty"
        empty.touch()
        too_big = self.root / "large"
        with too_big.open("wb") as stream:
            stream.truncate(MAX_UPLOAD + 1)
        for path in (".", self.name, link, fifo, empty, self.root, self.root / "missing", too_big):
            with self.assertRaises(ValueError):
                upload_summary(str(path))
