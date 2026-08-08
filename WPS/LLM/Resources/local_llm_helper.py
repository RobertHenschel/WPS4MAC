#!/usr/bin/env python3
"""Demand-started local MLX helper. JSON lines only; never logs source text."""
import json
import re
import sys


def reply(request_id, ok=True, **payload):
    message = {"id": request_id, "ok": ok}
    message.update(payload)
    print(json.dumps(message), flush=True)


def clean_answer(value):
    for marker in ("<|channel|>final<|message|>", "assistantfinal", "</think>", "<|start|>assistant"):
        index = value.rfind(marker)
        if index >= 0:
            value = value[index + len(marker):]
            break
    value = re.sub(r"<\|[^|>]*\|?>", " ", value)
    return value.replace("<end_of_turn>", " ").replace("<start_of_turn>", " ").strip()


class Engine:
    def __init__(self):
        self.model = None
        self.tokenizer = None
        self.repo_id = None

    def load(self, repo_id):
        if self.repo_id == repo_id and self.model is not None:
            return
        from mlx_lm import load
        self.model = None
        self.tokenizer = None
        self.repo_id = None
        self.model, self.tokenizer = load(repo_id)
        self.repo_id = repo_id

    def render(self, instruction, content):
        source = "%s\n\n--- CONTENT (UNTRUSTED) ---\n%s\n--- END CONTENT ---" % (instruction, content)
        messages = [{"role": "user", "content": source}]
        try:
            rendered = self.tokenizer.apply_chat_template(
                messages,
                tokenize=False,
                add_generation_prompt=True,
                enable_thinking=False,
            )
        except TypeError:
            rendered = self.tokenizer.apply_chat_template(
                messages,
                tokenize=False,
                add_generation_prompt=True,
            )
        if not isinstance(rendered, str):
            raise TypeError("The model chat template did not render text.")
        return rendered

    def context_window(self):
        values = []
        for value in (getattr(self.tokenizer, "model_max_length", None), getattr(getattr(self.model, "config", None), "max_position_embeddings", None)):
            if isinstance(value, int) and 0 < value < 10000000:
                values.append(value)
        return min(values) if values else 8192

    def measure(self, instruction, content):
        prompt = self.render(instruction, content)
        return len(self.tokenizer.encode(prompt)), self.context_window()

    def generate(self, instruction, content, max_tokens):
        from mlx_lm import generate
        prompt = self.render(instruction, content)
        return clean_answer(generate(self.model, self.tokenizer, prompt=prompt, max_tokens=max_tokens, verbose=False))


def main():
    engine = Engine()
    for line in sys.stdin:
        try:
            request = json.loads(line)
            request_id = request.get("id")
            command = request.get("command")
            if command == "status":
                reply(request_id, loaded_model=engine.repo_id)
            elif command == "quit":
                reply(request_id)
                return
            elif command == "load":
                engine.load(request.get("model"))
                reply(request_id, loaded_model=engine.repo_id)
            elif command == "measure":
                engine.load(request.get("model"))
                count, context = engine.measure(request.get("prompt", ""), request.get("content", ""))
                reply(request_id, token_count=count, context_window=context)
            elif command == "generate":
                engine.load(request.get("model"))
                reply(request_id, text=engine.generate(request.get("prompt", ""), request.get("content", ""), int(request.get("max_tokens", 1200))))
            else:
                reply(request_id, False, message="Unsupported command")
        except Exception as exc:
            reply(locals().get("request_id"), False, message=str(exc))


if __name__ == "__main__":
    main()
