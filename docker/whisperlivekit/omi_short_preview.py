"""Opt-in short preview for the shared WhisperLiveKit service on Bastion."""

import hashlib
from pathlib import Path


def live_health(engine, config, gate, capabilities):
    """Describe the shared worker without opening a stream or claiming any speaker labels."""
    loaded = engine is not None
    enabled = bool(config.diarization)
    diarization = enabled and getattr(engine, 'diarization_model', None) is not None
    return {
        'status': 'ok' if loaded else 'loading',
        'backend': config.backend if loaded else None,
        'ready': loaded and (not enabled or diarization),
        'diarization': diarization,
        'active': gate.active_sessions > 0,
        'busy': gate.active_sessions >= gate.capacity,
        'session_capacity': gate.capacity,
        'live_tuning': capabilities(config) if loaded else None,
    }


# Bounds are measured on the ASR audio clock, independently of speaker lag.
def short_hypothesis(tokens, committed_end):
    candidates = [token for token in tokens if token.start is not None and token.end is not None
                  and token.end >= token.start and token.end > committed_end and token.text.strip()]
    if not candidates:
        return []
    cutoff = max(token.end for token in candidates) - 2.0
    return [token for token in candidates if token.start >= cutoff]


def capture_hypothesis(processor, buffer):
    """Capture the words from the same LocalAgreement update as the committed tokens."""
    if not processor.omi_short_preview or not buffer.text:
        return ()
    return tuple(processor.transcription.transcript_buffer.buffer)


SHARED_SOURCE = {
    'audio_processor.py': 'bd1d40ea7d4efc2e9ed878db6b600bcaaff3ec3e2412105bea6a6a86d8702498',
    'basic_server.py': '224969af6bd4052228c29ff3f66cf159b06fbc5d35881aa426ab5b8dadd757c9',
    'timed_objects.py': '1eccbd626ba3a95f5aecf66825f7f1c2e284b1e70e67a73ef68470747306a997',
    'tokens_alignment.py': (
        'b89bb7c18ab8b4b1355ae824a7ff50739ef1a90dcbfc0241a0871150245687fb'
    ),
}


def patch_shared(source_dir, output_dir):
    """Prepare mountable modules from the attested shared WLK source."""
    sources = {}
    for name, digest in SHARED_SOURCE.items():
        data = (source_dir / name).read_bytes()
        if hashlib.sha256(data).hexdigest() != digest:
            raise ValueError(f'Unexpected shared WhisperLiveKit source: {name}')
        sources[name] = data.decode()

    def replace(name, before, after, count=1):
        if sources[name].count(before) != count:
            raise ValueError(f'Unexpected short preview patch anchor in {name}: {before.strip()}')
        sources[name] = sources[name].replace(before, after)

    server = 'basic_server.py'
    replace(server, '''@app.get("/health")
async def health():
    """Health check endpoint."""
    global transcription_engine
    backend = getattr(transcription_engine.config, "backend", "whisper") if transcription_engine else None
    return JSONResponse({
        "status": "ok",
        "backend": backend,
        "ready": transcription_engine is not None,
        "live_tuning": capabilities(config) if transcription_engine else None,
    })''', '''@app.get("/health")
@app.get("/asr/health")
async def health():
    from whisperlivekit.omi_short_preview import live_health
    return JSONResponse(live_health(transcription_engine, config, _asr_gate, capabilities))''')
    replace(server, '@app.websocket("/asr")\n', '@app.websocket("/asr/omi")\n@app.websocket("/asr")\n')
    replace(server, '    await websocket.accept()\n    logger.info(', '''
    audio_processor.omi_short_preview = (
        websocket.url.path == "/asr/omi" and config.backend_policy == "localagreement"
    )
    audio_processor.tokens_alignment.omi_short_preview = audio_processor.omi_short_preview
    await websocket.accept()
    logger.info('''.lstrip('\n'))

    alignment = 'tokens_alignment.py'
    replace(alignment, '        if not diarization_segments:\n            punctuation_segments',
            '        short_preview = getattr(self, "omi_short_preview", False)\n'
            '        if not diarization_segments and not short_preview:\n            punctuation_segments')
    replace(alignment, 'max(segment.end for segment in diarization_segments)',
            'max((segment.end for segment in diarization_segments), default=0.0)')
    replace(alignment, '            if buffering_suffix or token.start >= last_diarization_end:',
            '            if not short_preview and (buffering_suffix or token.start >= last_diarization_end):')

    processor = 'audio_processor.py'
    replace(processor, 'from whisperlivekit.live_tuning import coalesce_seconds, apply_speaker_limit\n',
            'from whisperlivekit.live_tuning import coalesce_seconds, apply_speaker_limit\n'
            'from whisperlivekit.omi_short_preview import capture_hypothesis, short_hypothesis\n')
    replace(processor, '        self._fatal_asr_error = False\n',
            '        self.omi_short_preview = False\n'
            '        self.omi_hypothesis = ()\n'
            '        self._fatal_asr_error = False\n')
    # Inference, idle refresh and EOF publish under the same lock.
    assignment = '                    self.state.buffer_transcription = _buffer_transcript\n'
    replace(processor, assignment,
            assignment + '                    self.omi_hypothesis = capture_hypothesis(self, _buffer_transcript)\n',
            count=3)
    replace(processor, '            if not final_tokens and self.state.buffer_transcription and self.state.buffer_transcription.text:\n',
            '            if (not self.omi_short_preview and not final_tokens and self.state.buffer_transcription\n'
            '                    and self.state.buffer_transcription.text):\n')
    replace(processor, '                self.tokens_alignment.update()\n', '''
                async with self.lock:
                    self.tokens_alignment.update()
                    hypothesis = self.omi_hypothesis
                    committed_end = self.state.end_transcription_committed
'''.lstrip('\n'))
    replace(processor, '                response_status = "active_transcription"\n', '''
                preview_span = None
                if self.omi_short_preview:
                    tokens = [] if processing_done else short_hypothesis(hypothesis, committed_end)
                    buffer_transcription_text = self.sep.join(token.text for token in tokens).strip()
                    preview_span = [min(token.start for token in tokens), max(token.end for token in tokens)] if tokens else []

                response_status = "active_transcription"
'''.lstrip('\n'))
    replace(processor, '                    buffer_diarization=buffer_diarization_text,\n',
            '                    buffer_diarization=buffer_diarization_text,\n'
            '                    omi_preview_span=preview_span,\n')

    timed = 'timed_objects.py'
    replace(timed, '    lines: list[Segment] = field(default_factory=list)\n',
            '    lines: list[Segment] = field(default_factory=list)\n'
            '    omi_preview_span: Optional[List[float]] = None\n')
    replace(timed, '        if self.error:\n            _dict[\'error\'] = self.error\n',
            '        if self.omi_preview_span is not None:\n'
            '            _dict[\'omi_preview_span\'] = self.omi_preview_span\n'
            '        if self.error:\n            _dict[\'error\'] = self.error\n')

    for name, source in sources.items():
        compile(source, name, 'exec')
    output_dir.mkdir(parents=True, exist_ok=True)
    for name, source in sources.items():
        (output_dir / name).write_text(source)
    (output_dir / 'omi_short_preview.py').write_bytes(Path(__file__).read_bytes())


if __name__ == '__main__':
    import sys

    patch_shared(Path(sys.argv[1]), Path(sys.argv[2]))
