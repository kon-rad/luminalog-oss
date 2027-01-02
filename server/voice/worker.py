"""Single warm, offline English worker. Only ciphertext crosses the Unix socket."""
import base64
import json
import os
import socketserver
import time

import pyhpke
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305

SUITE = pyhpke.CipherSuite.new(pyhpke.KEMId.DHKEM_X25519_HKDF_SHA256,
                              pyhpke.KDFId.HKDF_SHA256, pyhpke.AEADId.CHACHA20_POLY1305)
INFO = b"argo/pocket/english_2026-10/v1"
MAX_FRAME = 700_000


class Voice:
    def __init__(self):
        import torch
        from pocket_tts import TTSModel
        torch.set_num_threads(2)
        self.model = TTSModel.load_model(language="english_2026-10")
        if not self.model.has_voice_cloning or self.model.sample_rate != 24000:
            raise RuntimeError("Clone-capable 24 kHz weights required")

    def __call__(self, raw, text):
        import torch
        from pocket_tts.models.tts_model import init_states
        model = self.model
        with torch.no_grad():
            # FluidAudio's projected prompt excludes the beginning-of-voice token.
            prompt = torch.frombuffer(bytearray(raw), dtype=torch.float32).reshape(1, -1, 1024)
            if not torch.isfinite(prompt).all() or not 0 < prompt.abs().max() < 10000:
                raise ValueError()
            if model.flow_lm.insert_bos_before_voice:
                prompt = torch.cat([model.flow_lm.bos_before_voice, prompt], dim=1)
            state = init_states(model.flow_lm, batch_size=1, sequence_length=prompt.shape[1])
            model._run_flow_lm_and_increment_step(model_state=state, audio_conditioning=prompt)
            samples = model.generate_audio(state, text).flatten()
            if not 240 <= samples.numel() <= 24_000 * 30 or not torch.isfinite(samples).all():
                raise ValueError()
            if samples.abs().max() < 0.001:
                raise ValueError()
            return (samples.clamp(-1, 1) * 32767).short().numpy().tobytes()


class Protocol:
    def __init__(self, render):
        self.keys = {}
        self.render = render

    def handle(self, request):
        now = time.monotonic()
        self.keys = {k: v for k, v in self.keys.items() if v[0] > now}
        owner = request["owner"]
        if request["op"] == "key":
            if len(self.keys) >= 128:
                raise ValueError()
            key = X25519PrivateKey.generate()
            public = key.public_key().public_bytes_raw()
            self.keys[public] = (now + 15, owner, key)
            return public
        if request["op"] != "speak":
            raise ValueError()
        public = base64.b64decode(request["key"], validate=True)
        _, expected, key = self.keys.pop(public)
        if owner != expected:
            raise ValueError()
        packet = base64.b64decode(request["packet"], validate=True)
        ctx = SUITE.create_recipient_context(packet[:32],
            pyhpke.KEMKey.from_pyca_cryptography_key(key), INFO)
        payload = ctx.open(packet[32:], bytes.fromhex(owner))
        size = int.from_bytes(payload[:4], 'big')
        if size < 4096 or size > 125 * 4096 or size % 4096 or len(payload) <= size + 4:
            raise ValueError()
        text = payload[4+size:].decode().strip()
        if not 0 < len(text) <= 600:
            raise ValueError()
        pcm = self.render(payload[4:4+size], text)
        nonce = os.urandom(12)
        return nonce + ChaCha20Poly1305(ctx.export(b"pcm", 32)).encrypt(nonce, pcm, None)


class Handler(socketserver.StreamRequestHandler):
    def handle(self):
        try:
            self.connection.settimeout(3)
            line = self.rfile.readline(MAX_FRAME)
            if line.endswith(b'\n'):
                self.wfile.write(self.server.protocol.handle(json.loads(line)))
        except Exception:
            # No prompts, audio, user IDs, exception messages or tracebacks in logs.
            return


if __name__ == "__main__":
    import resource
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    os.umask(0o117)
    os.environ["HF_HUB_OFFLINE"] = "1"
    os.environ["HF_HUB_DISABLE_TELEMETRY"] = "1"
    import logging
    logging.disable(logging.CRITICAL)
    protocol = Protocol(Voice())
    with socketserver.UnixStreamServer(os.environ["PERSONAL_VOICE_SOCKET"], Handler) as server:
        server.protocol = protocol
        server.serve_forever()
