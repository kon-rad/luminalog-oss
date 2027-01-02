import base64
import json
from pathlib import Path
import subprocess
import tempfile
import unittest

from hashlib import sha256
from worker import Protocol, Voice


class Interop(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.tmp.cleanup)
        folder = Path(cls.tmp.name)
        src = Path(__file__).resolve().parents[2] / 'ios/LuminaLog/Core/Voice/Local/PersonalSpeechPacket.swift'
        main = folder / 'main.swift'
        main.write_text('''
import Foundation
let packet = try PersonalSpeechPacket(publicKey: Data(base64Encoded: CommandLine.arguments[1])!,
    owner: "fictional", prompt: Data(repeating: 1, count: 4096), text: "Hello world.")
print(try String(decoding: JSONEncoder().encode(packet.request), as: UTF8.self))
fflush(stdout)
if let line = readLine() {
    let pcm = try packet.open(Data(base64Encoded: line)!)
    print(pcm == Data(repeating: 7, count: 480))
}
''')
        cls.client = folder / 'client'
        subprocess.run(['swiftc', src, main, '-o', cls.client], check=True)

    def setUp(self):
        self.calls = []
        def render(prompt, text):
            self.calls.append((prompt, text))
            return bytes([7]) * 480
        self.worker = Protocol(render)
        owner = sha256(b'fictional').hexdigest()
        key = self.worker.handle(dict(op='key', owner=owner))
        client = subprocess.Popen([self.client, base64.b64encode(key)], stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, text=True)
        self.client_proc = client
        self.addCleanup(lambda: client.communicate(timeout=3) if client.poll() is None else None)
        self.packet = dict(json.loads(client.stdout.readline()), owner=owner)

    def test_encrypted_round_trip_and_replay(self):
        response = self.worker.handle(self.packet)
        self.assertEqual(self.calls, [(bytes([1]) * 4096, 'Hello world.')])
        result, _ = self.client_proc.communicate(base64.b64encode(response).decode() + '\n')
        self.assertEqual(result.strip(), 'true')
        with self.assertRaises(KeyError):
            self.worker.handle(self.packet)
        self.assertEqual(len(self.calls), 1)

    def test_wrong_account(self):
        with self.assertRaises(ValueError):
            self.worker.handle(dict(self.packet, owner='ab' * 32))
        self.assertFalse(self.calls)

    def test_expired(self):
        from unittest.mock import patch
        with patch('worker.time.monotonic', return_value=float('inf')), self.assertRaises(KeyError):
            self.worker.handle(self.packet)
        self.assertFalse(self.calls)


class RenderValidation(unittest.TestCase):
    def test_conditioning_and_pcm(self):
        import torch
        from unittest.mock import patch, Mock
        voice = Voice.__new__(Voice)
        model = voice.model = Mock()
        model.flow_lm.insert_bos_before_voice = True
        model.flow_lm.bos_before_voice = torch.zeros(1, 1, 1024)
        raw = torch.ones(2, 1024).numpy().tobytes()
        with patch('pocket_tts.models.tts_model.init_states', return_value={}) as init:
            model.generate_audio.return_value = torch.tensor([-1., 1.] * 120)
            pcm = voice(raw, 'Fictional.')
            self.assertEqual(len(pcm), 480)
            init.assert_called_once_with(model.flow_lm, batch_size=1, sequence_length=3)
            for bad in [torch.zeros(240), torch.ones(2), torch.full((240,), float('nan'))]:
                model.generate_audio.return_value = bad
                with self.assertRaises(ValueError):
                    voice(raw, 'Fictional.')
            for bad in [torch.zeros(1024), torch.full((1024,), float('inf'))]:
                with self.assertRaises(ValueError):
                    voice(bad.numpy().tobytes(), 'Fictional.')
