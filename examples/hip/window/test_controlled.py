"""CPU coverage for the first publication without loading the HIP library."""

import importlib.util
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import torch


def load_helper(first):
    stub = SimpleNamespace(
        Clock=None, N=768, first=first, safe=None, save=None, tracing=False
    )
    path = Path(__file__).with_name("controlled.py")
    spec = importlib.util.spec_from_file_location("controlled", path)
    mod = importlib.util.module_from_spec(spec)
    with patch.dict(sys.modules, transport=stub):
        spec.loader.exec_module(mod)
    return mod


class ReferenceTests(unittest.TestCase):
    def test_shadow_can_start_without_prefill(self):
        module = load_helper(0)
        q = SimpleNamespace(gold=None)
        x = module._reference(q, "cpu")
        self.assertEqual(x.shape, (4, 192, 4096))
        self.assertTrue(torch.equal(x, module._reference(q, "cpu")))
        q.gold = bytes(x.numel())
        self.assertFalse(module._reference(q, "cpu").any())

    def test_no_synthetic_fallback_for_real_reads(self):
        module = load_helper(1)
        with self.assertRaisesRegex(ValueError, "verified seed"):
            module._reference(SimpleNamespace(gold=None), "cpu")
