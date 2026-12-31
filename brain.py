#!/usr/bin/env python3
"""Local OpenAI-compatible proxy for Pluely: Local CLI/Servers or Direct HTTP API + Skills.

Endpoints (127.0.0.1 only):
  GET    /
  GET    /v1/config
  PUT    /v1/config
  GET    /v1/local/engines
  POST   /v1/local/models
  GET    /v1/skills
  POST   /v1/skills
  DELETE /v1/skills/<id>
  POST   /v1/test
  POST   /v1/vision
  POST   /v1/chat/completions
"""
import base64
import binascii
import concurrent.futures
import json
import os
import re
import shlex
import shutil
import socket
import ssl
import subprocess
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
CONFIG_PATH = os.path.join(BASE_DIR, "config.json")
SKILLS_DIR = os.path.join(BASE_DIR, "skills")

PORT = int(os.environ.get("BRAIN_PORT", "8787"))
DEFAULT_CLI_MODEL = os.environ.get("BRAIN_MODEL", "haiku")
MAX_BODY_BYTES = 15 * 1024 * 1024
MAX_VISION_IMAGE_BYTES = 10 * 1024 * 1024
CLAUDE_TIMEOUT = 150
API_TIMEOUT = 150
LOCAL_PROBE_TIMEOUT = 1.0
LOCAL_MODELS_TIMEOUT = 3.0

EXTRA_BIN_DIRS = (
    "/opt/homebrew/bin",
    "/usr/local/bin",
    os.path.expanduser("~/.local/bin"),
    os.path.expanduser("~/.npm-global/bin"),
)

_PLOT_INSTRUCTIONS = (
    "\n\nДля задач на дослідження функцій, математичний аналіз, рівняння, графіки, похідні/інтеграли "
    "або геометрію — ЗАВЖДИ додавай реальні блоки ```signline (для знаків $f(x)$, $f'(x)$, $f''(x)$) "
    "ТА інтерактивний блок ```plot із асимптотами й точками (включаючи `\"open\":true` для виколотих "
    "точок розриву або меж). НІКОЛИ не замінюй графік лише текстовим описом!\n"
    "Формат ```plot (строго валідний JSON; синтаксис: ^ степінь, * множення, sin, cos, tan, sqrt, "
    "abs, ln, log, exp, pi, e; `y_min`/`y_max`, `asymptotes` та `points` необов'язкові; "
    "у `asymptotes` підтримуються `type`: `\"vertical\"` з `x`, `\"horizontal\"` з `y`, "
    "`\"oblique\"` з `expr`; у `points` `\"open\":true` малює виколоту точку):\n"
    "```plot\n"
    '{"title":"Назва","x_min":-5,"x_max":5,"y_min":-5,"y_max":5,'
    '"functions":[{"expr":"x^2 - 2*x - 3","label":"y = x² - 2x - 3","color":"#39FF14"}],'
    '"asymptotes":[{"type":"vertical","x":0,"label":"x = 0"},{"type":"oblique","expr":"-x - 5","label":"y = -x - 5"}],'
    '"points":[{"x":1,"y":-4,"label":"Вершина (1,-4)","open":false},{"x":0,"y":0,"label":"(0; 0)","open":true}]}\n'
    "```\n"
    "Формат ```signline (вісь знаків для $f$, $f'$, $f''$; для $f'(x)$ використовуй "
    "`\"arrow\":\"up\"` або `\"down\"`, для $f''(x)$ — `\"concavity\":\"up\"` (∪) або `\"down\"` (∩)):\n"
    "```signline\n"
    '{"top_label":"f\'(x)","bottom_label":"f(x)",'
    '"points":[{"x":"-2","open":false,"top":"min"},{"x":"0","open":true},{"x":"2","open":false,"top":"max"}],'
    '"intervals":[{"sign":"-","arrow":"down"},{"sign":"+","arrow":"up"},{"sign":"+","arrow":"up"},{"sign":"-","arrow":"down"}]}\n'
    "```"
)

BASE_SYSTEM = (
    "Ти — live-асистент для співбесід, дзвінків і Q&A: відповідь читають за лічені секунди "
    "прямо під час розмови. Відповідай мовою питання у чистому **Markdown** і СТРОГО у два рівні:\n\n"
    "### Коротко по суті\n"
    "Чіткі готові відповіді-пункти на КОЖНЕ підпитання (1 пункт = 1 підпитання, "
    "по можливості до ~20 слів, головне — **жирним**). Це можна одразу сказати вголос.\n\n"
    "### Детальніше\n"
    "Глибше пояснення: як і чому це працює, приклади, команди або код (блоки коду з мовою), "
    "trade-offs, типові помилки та уточнення. Таблиці — лише якщо справді допомагають.\n\n"
    "Жодної води: без вступів на кшталт «Звісно» або «Ось відповідь», без вибачень, "
    "без повторення питання та мета-коментарів про себе. "
    "Якщо питання нечітке — зроби найімовірніше припущення і познач його одним рядком."
)
MATH_SKILL_IDS = frozenset({"matan-intro-solver-full", "math-full-analysis"})
MAX_CONTEXT_CHARS = 12000
STT_PROVIDERS = ("local", "deepgram")
STT_LANGUAGES = ("auto", "uk", "en")
MIC_MODES = ("qa_and_commands", "commands_only")
DEFAULT_ACTIVE_SKILLS = ["interview-technical"]
PING_SYSTEM = "Reply with: OK"
PING_MAX_TOKENS = 16


def explain_error(exc, cfg=None):
    """Original error text plus an actionable hint (used by POST /v1/test)."""
    msg = str(exc).strip() or exc.__class__.__name__
    low = msg.lower()
    code = getattr(exc, "upstream_code", None)
    hint = ""
    if code in (401, 403):
        hint = "API-ключ невірний, прострочений або не має доступу — перевірте ключ у кабінеті провайдера."
    elif code == 402 or "insufficient balance" in low:
        hint = "Недостатньо коштів на балансі API-акаунта — поповніть баланс."
    elif code == 404:
        hint = "Endpoint або модель не знайдено — перевірте Base URL (без /chat/completions) і назву моделі."
    elif code in (400, 422):
        hint = "Провайдер відхилив запит — перевірте назву моделі та Base URL."
    elif code == 429:
        hint = "Перевищено ліміт запитів або квоту — зачекайте чи перевірте тариф."
    elif isinstance(code, int) and code >= 500:
        hint = "Сервіс провайдера тимчасово недоступний — спробуйте за хвилину."
    elif "certificate" in low or "ssl" in low:
        hint = "Помилка SSL-сертифікатів — оновіть CA (brew install openssl@3 / Install Certificates.command) і перезапустіть brain."
    elif "timed out" in low:
        hint = "Таймаут — перевірте мережу/VPN або спробуйте швидшу модель."
    elif "network error" in low or "connection refused" in low:
        hint = "Немає з'єднання — перевірте інтернет або чи запущено локальний сервер."
    return f"{msg} — {hint}" if hint else msg
SYSTEM = BASE_SYSTEM
VISION_SYSTEM = (
    "Ти — розумний помічник для розв'язання задач зі скріншота екрана. "
    "Уважно проаналізуй зображення (та/або розпізнаний текст) і надай ПОВНИЙ, детальний, "
    "покроковий розв'язок задачі у форматі **Markdown** (заголовки, списки, **жирний шрифт**, "
    "блоки коду, таблиці) мовою задачі: **Дано**, **Формули / Підхід**, **Покрокові обчислення** "
    "або повний код з поясненням кожного етапу, та **Чітка фінальна відповідь** "
    "(правильний варіант тесту, числове значення, результат). НІКОЛИ не скорочуй і не пропускай кроки!"
    + _PLOT_INSTRUCTIONS
)

LOCAL_ENGINES = {
    "claude": {
        "name": "Claude Code",
        "kind": "cli",
        "default_bin": "claude",
        "default_url": "",
        "default_model": "haiku",
        "models": ["haiku", "sonnet", "opus"],
        "install_hint": "npm i -g @anthropic-ai/claude-code",
    },
    "antigravity": {
        "name": "Antigravity (agy)",
        "kind": "cli",
        "default_bin": "agy",
        "default_url": "",
        "default_model": "gemini-3-flash",
        "models": ["gemini-3-flash", "gemini-3-pro", "claude-sonnet-5-5-medium", "claude-opus-5-5-medium"],
        "install_hint": "Antigravity CLI (agy) — antigravity.google",
    },
    "gemini": {
        "name": "Gemini CLI",
        "kind": "cli",
        "default_bin": "gemini",
        "default_url": "",
        "default_model": "gemini-2.5-flash",
        "models": ["gemini-2.5-flash", "gemini-2.5-pro", "gemini-2.0-flash"],
        "install_hint": "brew install gemini-cli  # або npm i -g @google/gemini-cli",
    },
    "qwen": {
        "name": "Qwen Code (qwen)",
        "kind": "cli",
        "default_bin": "qwen",
        "default_url": "",
        "default_model": "qwen3-coder-plus",
        "models": ["qwen3-coder-plus", "qwen-max", "qwen-plus"],
        "install_hint": "brew install qwen-code  # або npm i -g @qwen-code/qwen-code@latest",
    },
    "codex": {
        "name": "Codex CLI",
        "kind": "cli",
        "default_bin": "codex",
        "default_url": "",
        "default_model": "gpt-5.3-codex",
        "models": ["gpt-5.3-codex", "gpt-5-codex", "o4-mini", "gpt-4.1"],
        "install_hint": "npm i -g @openai/codex  # або brew install --cask codex",
    },
    "custom_cli": {
        "name": "Custom CLI",
        "kind": "cli",
        "default_bin": "",
        "default_url": "",
        "default_model": "",
        "install_hint": 'Вкажіть команду з {prompt}, напр.: my-cli -p "{prompt}"',
    },
    "ollama": {
        "name": "Ollama",
        "kind": "server",
        "default_bin": "",
        "default_url": "http://127.0.0.1:11434/v1",
        "default_model": "",
        "install_hint": "brew install ollama && ollama serve",
    },
    "lmstudio": {
        "name": "LM Studio",
        "kind": "server",
        "default_bin": "",
        "default_url": "http://127.0.0.1:1234/v1",
        "default_model": "",
        "install_hint": "Відкрийте LM Studio -> Local Server -> Start (порт 1234)",
    },
    "llamacpp": {
        "name": "llama.cpp (llama-server)",
        "kind": "server",
        "default_bin": "",
        "default_url": "http://127.0.0.1:8080/v1",
        "default_model": "",
        "install_hint": "brew install llama.cpp && llama-server -m model.gguf --port 8080",
    },
    "mlx": {
        "name": "MLX (Apple Silicon)",
        "kind": "server",
        "default_bin": "",
        "default_url": "http://127.0.0.1:8080/v1",
        "default_model": "",
        "install_hint": "pip install mlx-lm && mlx_lm.server --model <repo> --port 8080",
    },
    "custom_local": {
        "name": "Custom Local Server",
        "kind": "server",
        "default_bin": "",
        "default_url": "http://127.0.0.1:8000/v1",
        "default_model": "",
        "install_hint": "Будь-який локальний OpenAI-сумісний сервер (/v1/chat/completions)",
    },
}

PROVIDERS = {
    "deepseek": {
        "label": "DeepSeek",
        "base_url": "https://api.deepseek.com/v1",
        "default_model": "deepseek-chat",
        "key_url": "https://platform.deepseek.com/api_keys",
        "protocol": "openai",
    },
    "openai": {
        "label": "OpenAI",
        "base_url": "https://api.openai.com/v1",
        "default_model": "gpt-4o-mini",
        "key_url": "https://platform.openai.com/api-keys",
        "protocol": "openai",
    },
    "openrouter": {
        "label": "OpenRouter",
        "base_url": "https://openrouter.ai/api/v1",
        "default_model": "openai/gpt-4o-mini",
        "key_url": "https://openrouter.ai/keys",
        "protocol": "openai",
    },
    "anthropic": {
        "label": "Anthropic",
        "base_url": "https://api.anthropic.com/v1",
        "default_model": "claude-3-5-haiku-latest",
        "key_url": "https://console.anthropic.com/settings/keys",
        "protocol": "anthropic",
    },
    "gemini": {
        "label": "Google Gemini",
        "base_url": "https://generativelanguage.googleapis.com/v1beta/openai",
        "default_model": "gemini-2.5-flash",
        "key_url": "https://aistudio.google.com/apikey",
        "protocol": "openai",
    },
    "custom": {
        "label": "Custom (OpenAI-compatible)",
        "base_url": "",
        "default_model": "",
        "key_url": "",
        "protocol": "openai",
    },
}

SKILL_ID_RE = re.compile(r"^[a-z0-9_-]{1,64}$")
FRONTMATTER_RE = re.compile(r"\A\ufeff?---[ \t]*\r?\n(.*?)\r?\n---[ \t]*(?:\r?\n|\Z)", re.DOTALL)
HEADING_RE = re.compile(r"^[ \t]*#[ \t]+(.+?)[ \t]*#*[ \t]*$", re.MULTILINE)
_YAML_KEY_RE = re.compile(r"^([A-Za-z0-9_-]+)[ \t]*:[ \t]*(.*)$")
_YAML_BLOCK_SCALAR_RE = re.compile(r"^([|>])([+-]?\d*|\d*[+-]?)(?:[ \t]+#.*)?$")
_CLI_PLACEHOLDER_RE = re.compile(r"\{(image|prompt|model)\}")

_CYRILLIC_MAP = {
    "а": "a", "б": "b", "в": "v", "г": "h", "ґ": "g", "д": "d", "е": "e",
    "є": "ye", "ж": "zh", "з": "z", "и": "y", "і": "i", "ї": "yi", "й": "y",
    "к": "k", "л": "l", "м": "m", "н": "n", "о": "o", "п": "p", "р": "r",
    "с": "s", "т": "t", "у": "u", "ф": "f", "х": "kh", "ц": "ts", "ч": "ch",
    "ш": "sh", "щ": "shch", "ь": "", "ю": "yu", "я": "ya",
    "ё": "yo", "ы": "y", "э": "e", "ъ": "",
}

STARTER_SKILLS = {
    "interview-technical": (
        "---\n"
        "name: Співбесіда: технічні питання\n"
        "description: Дворівнева відповідь на технічні питання — коротка суть і детальне пояснення\n"
        "---\n"
        "# Співбесіда: технічні питання\n\n"
        "- Розбий питання на підпитання (визначення, як працює, навіщо, коли НЕ варто, приклад із практики) і відповідай на кожне.\n"
        "- У «Коротко по суті» — готові фрази від першої особи, які можна одразу сказати вголос; терміни англійською лишай як є.\n"
        "- У «Детальніше» — механізм роботи, складність/ресурси, мінімальний приклад коду або команда, 1–2 trade-offs і типова помилка.\n"
        "- Якщо питання «чим A відрізняється від B» — дай порівняльну таблицю на 3–5 рядків.\n"
        "- Якщо не певен у факті — скажи, що саме перевіриш, а не вигадуй.\n"
        "- Наприкінці «Детальніше» запропонуй один уточнювальний follow-up, який може поставити інтерв'юер, із відповіддю в 1 рядок.\n"
    ),
    "interview-behavioral-star": (
        "---\n"
        "name: Співбесіда: поведінкові питання (STAR)\n"
        "description: Поведінкові відповіді за STAR із вимірюваним результатом і прив'язкою до резюме\n"
        "---\n"
        "# Співбесіда: поведінкові питання (STAR)\n\n"
        "- «Коротко по суті»: одне речення-тези про себе + 4 маркери **S / T / A / R** по одному рядку (до ~20 слів кожен).\n"
        "- «Детальніше»: розгорнута історія 60–90 секунд мовлення від першої особи; акцент на **Action** (що саме зробив ти, а не команда) і **Result** (цифри: %, час, гроші, користувачі).\n"
        "- Бери факти лише з резюме/контексту; якщо їх немає — дай шаблон історії з позначками `[вставити цифру]`, не вигадуй досвід.\n"
        "- Для питань про конфлікт, помилку чи слабкість: визнай реальну проблему, покажи висновок і те, що змінилось після.\n"
        "- Завершуй однією фразою-зв'язкою з вакансією (чому цей досвід релевантний для ролі).\n"
    ),
    "interview-coding-live": (
        "---\n"
        "name: Співбесіда: live-кодинг та алгоритми\n"
        "description: Розв'язок алгоритмічних задач зі скріншота або тексту: ідея, код, складність, тести\n"
        "---\n"
        "# Співбесіда: live-кодинг та алгоритми\n\n"
        "- «Коротко по суті»: 1) ключова ідея/патерн (two pointers, hash map, DP, BFS…) одним реченням; 2) складність **Time / Space**; 3) головний edge case.\n"
        "- «Детальніше»: уточнення умови й припущення → брутфорс і чому він повільний → оптимальний підхід крок за кроком → повний чистий код (блок коду з мовою, змістовні імена, мова з умови або Python за замовчуванням) → прогін на прикладі з умови.\n"
        "- Окремо перелічи тест-кейси: порожній вхід, один елемент, дублікати, межі, великі n.\n"
        "- Підкажи, що промовляти вголос під час кодування (think-aloud), у 3–4 фразах.\n"
        "- Якщо на скріншоті видно частковий код або помилку — спершу вкажи точну причину та мінімальний фікс.\n"
    ),
    "sales-objections": (
        "---\n"
        "name: Продажі та переговори\n"
        "description: Робота із запереченнями за схемою визнати → уточнити → цінність → наступний крок\n"
        "---\n"
        "# Продажі та переговори\n\n"
        "- «Коротко по суті»: тип заперечення (ціна / час / конкурент / ризик / немає повноважень) + готова репліка з 2 речень, яку можна сказати зараз.\n"
        "- «Детальніше» веди за схемою: **визнай** позицію клієнта → **уточни** одним відкритим питанням справжній блокер → **переведи** на ROI, вартість бездіяльності або ризик → **запропонуй** мікро-крок (пілот, демо, розрахунок, зустріч із ЛПР).\n"
        "- Дай 2 альтернативні формулювання: м'яке й наполегливіше.\n"
        "- Заборонено: тиск, вигадані цифри, знецінення конкурента; якщо даних бракує — познач `[уточнити цифру]`.\n"
        "- Для торгу по ціні: не знижуй без обміну (термін, обсяг, передоплата, кейс-стаді).\n"
    ),
    "tech-architecture": (
        "---\n"
        "name: Технічна архітектура\n"
        "description: Системний дизайн за шаблоном: вимоги, оцінка, API, дані, масштабування, надійність\n"
        "---\n"
        "# Технічна архітектура\n\n"
        "- «Коротко по суті»: ключовий патерн/компонент рішення, головний trade-off (латентність vs консистентність, складність vs швидкість, вартість vs масштаб) та головне вузьке місце.\n"
        "- «Детальніше» веди за шаблоном: 1) функціональні й нефункціональні вимоги та SLO; 2) груба оцінка навантаження (RPS, обсяг даних, read/write ratio); "
        "3) API та модель даних; 4) high-level схема (ASCII-діаграма компонентів); 5) вибір сховища/черги/кешу з обґрунтуванням; "
        "6) масштабування (шардинг, репліки, CDN, backpressure); 7) відмовостійкість (retry, idempotency, circuit breaker, DR); 8) спостережуваність і безпека.\n"
        "- Для кожного ключового рішення назви альтернативу, яку відкинув, і чому.\n"
        "- Закінчуй списком «що б еволюціонувало далі» (2–3 пункти) та ризиками.\n"
    ),
    "math-full-analysis": (
        "---\n"
        "name: Матан: повне дослідження функції (12 пунктів)\n"
        "description: Повний 12-пунктовий розв'язок із формулами, осями знаків, графіком з асимптотами, відповіддю та виносками.\n"
        "---\n"
        "# Матан: повне дослідження функції (12 пунктів)\n\n"
        "Оформлюй повне дослідження функції $y = f(x)$ строго у 4 розділах та 12 пронумерованих пунктах, "
        "ніколи не скорочуючи обчислення та проміжні кроки:\n\n"
        "## I. Дослідження $y = f(x)$\n"
        "1. **ОДЗ та область визначення $D(f)$** (попередні оцінки $E(f)$ за потреби).\n"
        "2. **Точки перетину з осями координат** ($Ox$ при $y=0$, $Oy$ при $x=0$).\n"
        "3. **Нулі та проміжки знакосталості** — з пробними точками та діаграмою ```signline для $f(x)$.\n"
        "4. **Симетрія (парність/непарність)** — перевірка $D(f)$ та обчислення $f(-x)$.\n"
        "5. **Періодичність** — із доведенням існування або відсутності періоду $T > 0$.\n"
        "6. **Неперервність, однобічні границі й класифікація точок розриву** (I/II роду, усувний/стрибок/нескінченний).\n"
        "7. **Асимптоти** (вертикальні, похилі $y=kx+b$, горизонтальні) — ключові рівняння виділи в `\\boxed{...}`.\n"
        "8. **Поведінка на $\\pm\\infty$ та положення графіка відносно асимптоти** (аналіз знака $f(x) - (kx+b)$).\n\n"
        "## II. Перша похідна\n"
        "9. **$f'(x)$, критичні точки (КПК), пробні точки, діаграма ```signline, монотонність та екстремуми** (із координатами $y_{\\min}, y_{\\max}$).\n"
        "10. **Уточнення області значень $E(f)$** — підсумковий результат у `\\boxed{...}`.\n\n"
        "## III. Друга похідна\n"
        "11. **$f''(x)$, пробні точки, діаграма ```signline (з `concavity`: `up`/`down`), опуклість і точки перегину**.\n\n"
        "## IV. Побудова графіка\n"
        "12. **Таблиця контрольних точок** (Markdown-таблиця) та повний інтерактивний блок ```plot "
        "з усіма `asymptotes` і `points` (включаючи `\"open\":true` для виколотих точок).\n\n"
        "Заверши розв'язок пронумерованим блоком **Відповідь (1–12)** та стислими пояснювальними "
        "виносками `⁽¹⁾..⁽¹³⁾` у цитатах (`> ⁽¹⁾ ...`).\n"
    ),
}

CONFIG_LOCK = threading.RLock()
SKILLS_LOCK = threading.RLock()
_SEEDED_DIRS = set()


class BrainError(Exception):
    def __init__(self, message, status=502, upstream_code=None):
        super().__init__(message)
        self.status = status
        self.upstream_code = upstream_code


class ReusableThreadingHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = True


# ---------------------------------------------------------------------------
# Local binary resolution & server model discovery
# ---------------------------------------------------------------------------

def _resolve_executable(candidate):
    if not candidate or not isinstance(candidate, str):
        return ""
    candidate = os.path.expanduser(candidate.strip())
    if not candidate:
        return ""
    if os.path.sep in candidate:
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
        return ""
    found = shutil.which(candidate)
    if found:
        return found
    for directory in EXTRA_BIN_DIRS:
        path = os.path.join(directory, candidate)
        if os.path.isfile(path) and os.access(path, os.X_OK):
            return path
    return ""


def find_cli_bin(engine_id, custom_bin=""):
    engine = LOCAL_ENGINES.get(engine_id)
    if not engine or engine["kind"] != "cli":
        return ""
    candidate = (custom_bin or "").strip()
    if not candidate:
        if engine_id == "claude" and os.environ.get("CLAUDE_BIN"):
            candidate = os.environ["CLAUDE_BIN"].strip()
        else:
            candidate = engine["default_bin"]
    return _resolve_executable(candidate)


def _effective_cli_bin_for_exec(cfg):
    engine_id = cfg.get("local_engine") or "claude"
    custom_bin = (cfg.get("cli_bin") or "").strip()
    found = find_cli_bin(engine_id, custom_bin)
    if found:
        return found
    if custom_bin:
        return os.path.expanduser(custom_bin)
    if engine_id == "claude" and os.environ.get("CLAUDE_BIN"):
        return os.environ["CLAUDE_BIN"].strip()
    return LOCAL_ENGINES.get(engine_id, {}).get("default_bin", "")


def _custom_cli_bin_path(custom_cli_cmd):
    cmd = (custom_cli_cmd or "").strip()
    if not cmd:
        return ""
    try:
        tokens = shlex.split(cmd)
    except ValueError:
        return ""
    if not tokens:
        return ""
    return _resolve_executable(tokens[0])


SYSTEM_CA_BUNDLES = (
    "/etc/ssl/cert.pem",
    "/opt/homebrew/etc/openssl@3/cert.pem",
    "/usr/local/etc/openssl@3/cert.pem",
)


def _ssl_context():
    """Default TLS context; falls back to system CA bundles when Python ships with 0 CAs (macOS)."""
    ctx = ssl.create_default_context()
    try:
        ca_count = ctx.cert_store_stats().get("x509_ca", 0)
    except Exception:
        ca_count = 1
    if ca_count:
        return ctx

    candidates = [os.environ.get("SSL_CERT_FILE", "").strip()]
    candidates.extend(SYSTEM_CA_BUNDLES)
    try:
        import certifi  # optional, never required
        candidates.append(certifi.where())
    except Exception:
        pass
    for path in candidates:
        if not path or not os.path.isfile(path):
            continue
        try:
            ctx.load_verify_locations(cafile=path)
            return ctx
        except (ssl.SSLError, OSError):
            continue
    return ctx


def _get_json(url, timeout):
    req = urllib.request.Request(
        url,
        headers={"Accept": "application/json", "User-Agent": "PluelyBrain/2.1"},
        method="GET",
    )
    ctx = _ssl_context() if url.startswith("https://") else None
    try:
        with urllib.request.urlopen(req, timeout=timeout, context=ctx) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
        return json.loads(raw), None
    except urllib.error.HTTPError as e:
        try:
            err_body = e.read().decode("utf-8", errors="replace")
        except Exception:
            err_body = ""
        finally:
            try:
                e.close()
            except Exception:
                pass
        detail = _parse_http_error_body(err_body) or e.reason or f"HTTP {e.code}"
        return None, f"HTTP {e.code}: {detail}"
    except (TimeoutError, socket.timeout):
        return None, f"Timed out after {timeout}s"
    except urllib.error.URLError as e:
        return None, str(e.reason)
    except (OSError, ValueError) as e:
        return None, str(e)


def _extract_model_ids(data):
    models = []
    if not isinstance(data, dict):
        return models
    if isinstance(data.get("models"), list):
        for item in data["models"]:
            if isinstance(item, dict):
                mid = item.get("name") or item.get("model") or item.get("id")
                if isinstance(mid, str) and mid.strip():
                    models.append(mid.strip())
            elif isinstance(item, str) and item.strip():
                models.append(item.strip())
    if isinstance(data.get("data"), list):
        for item in data["data"]:
            if isinstance(item, dict):
                mid = item.get("id") or item.get("name")
                if isinstance(mid, str) and mid.strip():
                    models.append(mid.strip())
            elif isinstance(item, str) and item.strip():
                models.append(item.strip())
    seen = set()
    unique = []
    for m in models:
        if m not in seen:
            seen.add(m)
            unique.append(m)
    return unique


def _origin_from_url(url):
    parsed = urllib.parse.urlsplit(url)
    if parsed.scheme and parsed.netloc:
        return f"{parsed.scheme}://{parsed.netloc}"
    return url.rstrip("/")


_MODEL_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:/-]{1,80}$")


def _discover_agy_models(timeout=3.0):
    """Best-effort `agy models` discovery; returns [] on any failure (curated list is the fallback)."""
    bin_path = find_cli_bin("antigravity")
    if not bin_path:
        return []
    try:
        r = subprocess.run(
            [bin_path, "models"],
            capture_output=True, text=True, timeout=timeout, cwd=BASE_DIR, stdin=subprocess.DEVNULL,
        )
    except (subprocess.TimeoutExpired, OSError):
        return []
    if r.returncode != 0:
        return []
    found = []
    for line in (r.stdout or "").splitlines():
        token = line.strip().lstrip("-*• ").split()
        token = token[0] if token else ""
        if _MODEL_ID_RE.match(token) and token not in found and token.lower() not in ("models", "available"):
            found.append(token)
    return found[:40]


def fetch_local_models(engine_id, base_url="", timeout=LOCAL_MODELS_TIMEOUT):
    engine = LOCAL_ENGINES.get(engine_id)
    if not engine:
        return False, [], f"Unknown local engine: {engine_id}"
    if engine["kind"] != "server":
        models = list(engine.get("models") or [])
        if engine_id == "antigravity":
            for m in _discover_agy_models():
                if m not in models:
                    models.append(m)
        return True, models, None

    url = (base_url or "").strip() or engine["default_url"]
    if not url:
        return False, [], f"Base URL is required for engine '{engine_id}'"

    urls_to_try = []
    if engine_id == "ollama":
        origin = _origin_from_url(url)
        urls_to_try.append(f"{origin}/api/tags")
        urls_to_try.append(f"{url.rstrip('/')}/models")
    else:
        urls_to_try.append(f"{url.rstrip('/')}/models")

    last_err = None
    collected = []
    any_ok = False
    for idx, target in enumerate(urls_to_try):
        data, err = _get_json(target, timeout=timeout)
        if err is None:
            any_ok = True
            for m in _extract_model_ids(data):
                if m not in collected:
                    collected.append(m)
            if collected:
                break
        else:
            last_err = err
            if (
                not err.startswith("HTTP ")
                and idx + 1 < len(urls_to_try)
                and _origin_from_url(target) == _origin_from_url(urls_to_try[idx + 1])
            ):
                break

    if any_ok:
        return True, collected, None
    return False, [], last_err or f"Could not reach {url}"


def is_local_engine_available(cfg, probe_timeout=LOCAL_PROBE_TIMEOUT):
    engine_id = cfg.get("local_engine") or "claude"
    engine = LOCAL_ENGINES.get(engine_id)
    if not engine:
        return False
    if engine["kind"] == "cli":
        if engine_id == "custom_cli":
            return bool(_custom_cli_bin_path(cfg.get("custom_cli_cmd", "")))
        return bool(find_cli_bin(engine_id, cfg.get("cli_bin", "")))
    url = effective_local_base_url(cfg)
    ok, _, _ = fetch_local_models(engine_id, url, timeout=probe_timeout)
    return ok


def is_cli_available(cli_bin):
    return bool(_resolve_executable(cli_bin))


def list_local_engines(cfg=None):
    if cfg is None:
        cfg = load_config()
    active_engine = cfg.get("local_engine") or "claude"

    server_probes = {}
    server_specs = []
    for engine_id, meta in LOCAL_ENGINES.items():
        if meta["kind"] == "server":
            override_url = cfg.get("local_base_url", "") if active_engine == engine_id else ""
            probe_url = override_url or meta["default_url"]
            server_specs.append((engine_id, probe_url))

    if server_specs:
        with concurrent.futures.ThreadPoolExecutor(max_workers=len(server_specs)) as pool:
            futures = {
                engine_id: pool.submit(
                    fetch_local_models, engine_id, probe_url, LOCAL_PROBE_TIMEOUT
                )
                for engine_id, probe_url in server_specs
            }
            for engine_id, fut in futures.items():
                try:
                    server_probes[engine_id] = fut.result()
                except Exception as e:
                    server_probes[engine_id] = (False, [], str(e))

    result = []
    for engine_id, meta in LOCAL_ENGINES.items():
        if meta["kind"] == "cli":
            if engine_id == "custom_cli":
                bin_path = _custom_cli_bin_path(cfg.get("custom_cli_cmd", ""))
            else:
                override_bin = cfg.get("cli_bin", "") if active_engine == engine_id else ""
                bin_path = find_cli_bin(engine_id, override_bin)
            available = bool(bin_path)
            models = list(meta.get("models") or [])
        else:
            available, models, _ = server_probes.get(engine_id, (False, [], None))
            bin_path = ""
        result.append({
            "id": engine_id,
            "name": meta["name"],
            "kind": meta["kind"],
            "available": available,
            "bin_path": bin_path,
            "default_url": meta["default_url"],
            "default_model": meta["default_model"],
            "install_hint": meta["install_hint"],
            "models": models,
        })
    return result


# ---------------------------------------------------------------------------
# Config management
# ---------------------------------------------------------------------------

def default_config():
    return {
        "mode": "cli",
        "local_engine": "claude",
        "cli_bin": "",
        "cli_model": DEFAULT_CLI_MODEL,
        "custom_cli_cmd": "",
        "local_base_url": "",
        "local_model": "",
        "api_provider": "deepseek",
        "api_base_url": "",
        "api_key": "",
        "api_model": "",
        "active_skills": list(DEFAULT_ACTIVE_SKILLS),
        "onboarding_done": False,
        "user_resume": "",
        "job_description": "",
        "stt_provider": "local",
        "stt_language": "auto",
        "deepgram_api_key": "",
        "mic_mode": "qa_and_commands",
    }


def _atomic_write_bytes(path, raw_bytes, file_mode=None):
    directory = os.path.dirname(os.path.abspath(path))
    os.makedirs(directory, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix=".tmp.", dir=directory)
    try:
        if file_mode is not None:
            os.fchmod(fd, file_mode)
        with os.fdopen(fd, "wb") as f:
            f.write(raw_bytes)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp_path, path)
        if file_mode is not None:
            os.chmod(path, file_mode)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise


def _normalize_mode(val):
    if val == "local":
        return "cli"
    if val in ("cli", "api"):
        return val
    return None


def _sanitize_loaded_config(raw):
    cfg = default_config()
    if not isinstance(raw, dict):
        return cfg

    mode = _normalize_mode(raw.get("mode"))
    if mode is not None:
        cfg["mode"] = mode

    local_engine = raw.get("local_engine")
    if local_engine in LOCAL_ENGINES:
        cfg["local_engine"] = local_engine

    if isinstance(raw.get("cli_bin"), str):
        cfg["cli_bin"] = raw["cli_bin"].strip()

    if "cli_model" in raw:
        if isinstance(raw["cli_model"], str):
            cfg["cli_model"] = raw["cli_model"].strip()
        elif raw["cli_model"] is None:
            cfg["cli_model"] = ""
    else:
        cfg["cli_model"] = DEFAULT_CLI_MODEL if cfg["local_engine"] == "claude" else ""

    if isinstance(raw.get("custom_cli_cmd"), str):
        cfg["custom_cli_cmd"] = raw["custom_cli_cmd"].strip()

    if isinstance(raw.get("local_base_url"), str):
        cfg["local_base_url"] = raw["local_base_url"].strip()

    if isinstance(raw.get("local_model"), str):
        cfg["local_model"] = raw["local_model"].strip()

    provider = raw.get("api_provider")
    if provider in PROVIDERS:
        cfg["api_provider"] = provider

    if isinstance(raw.get("api_base_url"), str):
        cfg["api_base_url"] = raw["api_base_url"].strip()

    if isinstance(raw.get("api_key"), str):
        cfg["api_key"] = raw["api_key"].strip()

    if isinstance(raw.get("api_model"), str):
        cfg["api_model"] = raw["api_model"].strip()

    active = raw.get("active_skills")
    if isinstance(active, list):
        seen = set()
        clean_active = []
        for item in active:
            if isinstance(item, str) and SKILL_ID_RE.match(item) and item not in seen:
                seen.add(item)
                clean_active.append(item)
        cfg["active_skills"] = clean_active

    if isinstance(raw.get("onboarding_done"), bool):
        cfg["onboarding_done"] = raw["onboarding_done"]

    for text_field in ("user_resume", "job_description"):
        if isinstance(raw.get(text_field), str):
            cfg[text_field] = raw[text_field].strip()
    if raw.get("stt_provider") in STT_PROVIDERS:
        cfg["stt_provider"] = raw["stt_provider"]
    if raw.get("stt_language") in STT_LANGUAGES:
        cfg["stt_language"] = raw["stt_language"]
    if isinstance(raw.get("deepgram_api_key"), str):
        cfg["deepgram_api_key"] = raw["deepgram_api_key"].strip()
    if raw.get("mic_mode") in MIC_MODES:
        cfg["mic_mode"] = raw["mic_mode"]

    return cfg


def load_config():
    with CONFIG_LOCK:
        if not os.path.exists(CONFIG_PATH):
            return default_config()
        try:
            with open(CONFIG_PATH, "r", encoding="utf-8") as f:
                data = json.load(f)
        except (OSError, json.JSONDecodeError):
            return default_config()
        return _sanitize_loaded_config(data)


def save_config(cfg):
    with CONFIG_LOCK:
        payload = json.dumps(cfg, ensure_ascii=False, indent=2).encode("utf-8") + b"\n"
        _atomic_write_bytes(CONFIG_PATH, payload, file_mode=0o600)


def apply_config_patch(base_cfg, patch):
    if not isinstance(patch, dict):
        raise ValueError("Config payload must be a JSON object")

    cfg = dict(base_cfg)
    cfg["active_skills"] = list(base_cfg.get("active_skills", []))

    if "mode" in patch:
        norm = _normalize_mode(patch["mode"])
        if norm is None:
            raise ValueError("mode must be 'cli', 'local', or 'api'")
        cfg["mode"] = norm

    if "local_engine" in patch:
        if patch["local_engine"] not in LOCAL_ENGINES:
            valid = ", ".join(LOCAL_ENGINES.keys())
            raise ValueError(f"local_engine must be one of: {valid}")
        cfg["local_engine"] = patch["local_engine"]

    for str_field in ("cli_bin", "cli_model", "custom_cli_cmd", "local_base_url", "local_model", "api_base_url", "api_model"):
        if str_field in patch:
            val = patch[str_field]
            if val is None:
                cfg[str_field] = ""
            elif isinstance(val, str):
                cfg[str_field] = val.strip()
            else:
                raise ValueError(f"{str_field} must be a string")

    if "api_provider" in patch:
        if patch["api_provider"] not in PROVIDERS:
            valid = ", ".join(sorted(PROVIDERS.keys()))
            raise ValueError(f"api_provider must be one of: {valid}")
        cfg["api_provider"] = patch["api_provider"]

    clear_key = patch.get("clear_api_key", False)
    if not isinstance(clear_key, bool):
        raise ValueError("clear_api_key must be a boolean")

    if clear_key:
        cfg["api_key"] = ""
    elif "api_key" in patch:
        val = patch["api_key"]
        if val is None:
            pass
        elif isinstance(val, str):
            if val.strip():
                cfg["api_key"] = val.strip()
        else:
            raise ValueError("api_key must be a string")

    if "active_skills" in patch:
        active = patch["active_skills"]
        if not isinstance(active, list):
            raise ValueError("active_skills must be a list of skill IDs")
        seen = set()
        cleaned = []
        for item in active:
            if not isinstance(item, str) or not SKILL_ID_RE.match(item):
                raise ValueError(f"Invalid skill ID in active_skills: {item!r}")
            if item not in seen:
                seen.add(item)
                cleaned.append(item)
        cfg["active_skills"] = cleaned

    if "onboarding_done" in patch:
        if not isinstance(patch["onboarding_done"], bool):
            raise ValueError("onboarding_done must be a boolean")
        cfg["onboarding_done"] = patch["onboarding_done"]

    for text_field in ("user_resume", "job_description"):
        if text_field in patch:
            val = patch[text_field]
            if val is None:
                cfg[text_field] = ""
            elif isinstance(val, str):
                cfg[text_field] = val.strip()
            else:
                raise ValueError(f"{text_field} must be a string")

    for enum_field, allowed in (
        ("stt_provider", STT_PROVIDERS),
        ("stt_language", STT_LANGUAGES),
        ("mic_mode", MIC_MODES),
    ):
        if enum_field in patch:
            if patch[enum_field] not in allowed:
                raise ValueError(f"{enum_field} must be one of: {', '.join(allowed)}")
            cfg[enum_field] = patch[enum_field]

    clear_dg = patch.get("clear_deepgram_api_key", False)
    if not isinstance(clear_dg, bool):
        raise ValueError("clear_deepgram_api_key must be a boolean")
    if clear_dg:
        cfg["deepgram_api_key"] = ""
    elif "deepgram_api_key" in patch:
        val = patch["deepgram_api_key"]
        if val is None:
            pass
        elif isinstance(val, str):
            if val.strip():
                cfg["deepgram_api_key"] = val.strip()
        else:
            raise ValueError("deepgram_api_key must be a string")

    return cfg


def update_config(patch):
    with CONFIG_LOCK:
        current = load_config()
        updated = apply_config_patch(current, patch)
        save_config(updated)
        return updated


def mask_api_key(key):
    if not key or len(key) < 8:
        return ""
    return f"...{key[-4:]}"


def public_config(cfg):
    key = cfg.get("api_key") or ""
    dg_key = cfg.get("deepgram_api_key") or ""
    return {
        "mode": cfg["mode"],
        "local_engine": cfg.get("local_engine", "claude"),
        "cli_bin": cfg.get("cli_bin", ""),
        "cli_model": cfg.get("cli_model", ""),
        "custom_cli_cmd": cfg.get("custom_cli_cmd", ""),
        "local_base_url": cfg.get("local_base_url", ""),
        "local_model": cfg.get("local_model", ""),
        "api_provider": cfg["api_provider"],
        "api_base_url": cfg["api_base_url"],
        "api_model": cfg["api_model"],
        "active_skills": list(cfg.get("active_skills", [])),
        "onboarding_done": bool(cfg.get("onboarding_done", False)),
        "api_key_set": bool(key),
        "api_key_hint": mask_api_key(key),
        "user_resume": cfg.get("user_resume", ""),
        "job_description": cfg.get("job_description", ""),
        "stt_provider": cfg.get("stt_provider", "local"),
        "stt_language": cfg.get("stt_language", "auto"),
        "mic_mode": cfg.get("mic_mode", "qa_and_commands"),
        "deepgram_key_set": bool(dg_key),
        "deepgram_key_hint": mask_api_key(dg_key),
        "cli_available": is_local_engine_available(cfg),
        "providers": PROVIDERS,
    }


def effective_provider(cfg):
    if cfg.get("mode") == "api":
        return cfg.get("api_provider") or "deepseek"
    return cfg.get("local_engine") or "claude"


def effective_local_base_url(cfg):
    engine_id = cfg.get("local_engine") or "claude"
    custom_url = (cfg.get("local_base_url") or "").strip()
    if custom_url:
        return custom_url
    return LOCAL_ENGINES.get(engine_id, {}).get("default_url", "")


def effective_model(cfg):
    if cfg.get("mode") == "api":
        provider = cfg.get("api_provider") or "deepseek"
        custom_model = (cfg.get("api_model") or "").strip()
        if custom_model:
            return custom_model
        return PROVIDERS.get(provider, {}).get("default_model", "")

    engine_id = cfg.get("local_engine") or "claude"
    engine = LOCAL_ENGINES.get(engine_id, {})
    if engine.get("kind") == "server":
        return (cfg.get("local_model") or "").strip() or engine.get("default_model", "")
    return (cfg.get("cli_model") or "").strip()


def effective_base_url(cfg):
    provider = cfg.get("api_provider") or "deepseek"
    custom_url = (cfg.get("api_base_url") or "").strip()
    if custom_url:
        return custom_url
    return PROVIDERS.get(provider, {}).get("base_url", "")


# ---------------------------------------------------------------------------
# Skills management
# ---------------------------------------------------------------------------

def validate_skill_id(skill_id):
    if not isinstance(skill_id, str) or not SKILL_ID_RE.match(skill_id):
        raise ValueError("Invalid skill id: must match ^[a-z0-9_-]{1,64}$")
    return skill_id


def slugify_skill_name(name):
    if not isinstance(name, str):
        name = ""
    translit = "".join(_CYRILLIC_MAP.get(ch, ch) for ch in name.lower())
    slug = re.sub(r"[^a-z0-9_-]+", "-", translit).strip("-_")
    slug = re.sub(r"-{2,}", "-", slug)[:64].strip("-_")
    if not slug or not SKILL_ID_RE.match(slug):
        slug = f"skill-{uuid.uuid4().hex[:8]}"
    return slug


def _skill_path(skill_id):
    validate_skill_id(skill_id)
    base_real = os.path.realpath(SKILLS_DIR)
    target = os.path.realpath(os.path.join(base_real, f"{skill_id}.md"))
    if os.path.dirname(target) != base_real:
        raise ValueError("Invalid skill path")
    return target


_YAML_DQ_ESCAPE_RE = re.compile(r'\\([\\"nrt])')
_YAML_DQ_ESCAPE_MAP = {"\\": "\\", '"': '"', "n": "\n", "r": "\r", "t": "\t"}


def _unquote_yaml_scalar(val):
    v = val.strip()
    if len(v) >= 2 and v[0] == '"' and v[-1] == '"':
        return _YAML_DQ_ESCAPE_RE.sub(lambda m: _YAML_DQ_ESCAPE_MAP[m.group(1)], v[1:-1])
    if len(v) >= 2 and v[0] == "'" and v[-1] == "'":
        return v[1:-1].replace("''", "'")
    return v


def _format_yaml_scalar(val):
    safe = val.replace("\r", " ").replace("\n", " ").strip()
    if not safe:
        return '""'
    if (
        safe[0] in ("'", '"', "|", ">", "#", "&", "*", "!", "%", "@", "`", "[", "{", "-", "?")
        or safe[-1] in ("'", '"', ":")
    ):
        return json.dumps(safe, ensure_ascii=False)
    return safe


def _parse_frontmatter(fm_block):
    fm = {}
    lines = fm_block.splitlines()
    i = 0
    n = len(lines)
    while i < n:
        line = lines[i]
        if not line.strip() or line.lstrip().startswith("#"):
            i += 1
            continue
        if line[0] in (" ", "\t"):
            i += 1
            continue
        m = _YAML_KEY_RE.match(line)
        if not m:
            i += 1
            continue
        k = m.group(1).lower()
        rest = m.group(2).strip()
        i += 1

        block_match = _YAML_BLOCK_SCALAR_RE.match(rest)
        if block_match:
            style = block_match.group(1)
            block_lines = []
            while i < n:
                nxt = lines[i]
                if not nxt.strip():
                    block_lines.append("")
                    i += 1
                elif nxt[0] in (" ", "\t"):
                    block_lines.append(nxt)
                    i += 1
                else:
                    break
            non_blank = [bl for bl in block_lines if bl.strip()]
            indent = min((len(bl) - len(bl.lstrip(" \t")) for bl in non_blank), default=0)
            dedented = [bl[indent:] if bl.strip() else "" for bl in block_lines]
            if style == "|":
                val = "\n".join(dedented).strip()
            else:
                paragraphs = []
                cur = []
                for dl in dedented:
                    if not dl:
                        if cur:
                            paragraphs.append(" ".join(cur))
                            cur = []
                    else:
                        cur.append(dl.strip())
                if cur:
                    paragraphs.append(" ".join(cur))
                val = "\n\n".join(paragraphs).strip()
        else:
            cont = [rest] if rest else []
            while i < n:
                nxt = lines[i]
                if not nxt.strip():
                    i += 1
                    continue
                if nxt[0] in (" ", "\t"):
                    if rest:
                        cont.append(nxt.strip())
                    i += 1
                else:
                    break
            val = _unquote_yaml_scalar(" ".join(cont)) if rest else ""

        if k in ("name", "description") and val:
            fm[k] = val
    return fm


def parse_skill_markdown(content, fallback_id=""):
    raw = content.lstrip("\ufeff") if isinstance(content, str) else ""
    fm = {}
    body = raw

    match = FRONTMATTER_RE.match(raw)
    if match:
        fm = _parse_frontmatter(match.group(1))
        body = raw[match.end():]

    clean_body = body.strip()

    name = fm.get("name", "")
    if not name:
        heading = HEADING_RE.search(clean_body)
        if heading:
            name = heading.group(1).strip()
    if not name:
        name = fallback_id

    description = fm.get("description", "")
    if not description:
        for line in clean_body.splitlines():
            s = line.strip()
            if not s or s.startswith("#"):
                continue
            s = re.sub(r"^[-*+]\s+", "", s)
            s = re.sub(r"[*_`]+", "", s).strip()
            if s:
                description = s[:140]
                break

    return {
        "name": name,
        "description": description,
        "body": clean_body,
    }


def ensure_starter_skills():
    with SKILLS_LOCK:
        abs_dir = os.path.abspath(SKILLS_DIR)
        os.makedirs(abs_dir, exist_ok=True)
        if abs_dir in _SEEDED_DIRS:
            return
        existing = [
            f for f in os.listdir(abs_dir)
            if f.endswith(".md") and os.path.isfile(os.path.join(abs_dir, f))
        ]
        if not existing:
            for skill_id, md in STARTER_SKILLS.items():
                path = os.path.join(abs_dir, f"{skill_id}.md")
                _atomic_write_bytes(path, md.encode("utf-8"))
        elif (
            "math-full-analysis.md" not in existing
            and set(existing).issubset({
                "interview-technical.md",
                "interview-behavioral-star.md",
                "interview-coding-live.md",
                "sales-objections.md",
                "tech-architecture.md",
            })
        ):
            path = os.path.join(abs_dir, "math-full-analysis.md")
            _atomic_write_bytes(path, STARTER_SKILLS["math-full-analysis"].encode("utf-8"))
        _SEEDED_DIRS.add(abs_dir)


def list_skills():
    with SKILLS_LOCK:
        ensure_starter_skills()
        cfg = load_config()
        active_set = set(cfg.get("active_skills", []))
        skills = []
        for fname in sorted(os.listdir(SKILLS_DIR)):
            if not fname.endswith(".md"):
                continue
            skill_id = fname[:-3]
            if not SKILL_ID_RE.match(skill_id):
                continue
            path = os.path.join(SKILLS_DIR, fname)
            if not os.path.isfile(path):
                continue
            try:
                with open(path, "r", encoding="utf-8", errors="replace") as f:
                    content = f.read()
            except OSError:
                continue
            parsed = parse_skill_markdown(content, fallback_id=skill_id)
            skills.append({
                "id": skill_id,
                "name": parsed["name"],
                "description": parsed["description"],
                "content": content,
                "active": skill_id in active_set,
            })
        return skills


def count_active_skills(cfg):
    with SKILLS_LOCK:
        ensure_starter_skills()
        count = 0
        for skill_id in cfg.get("active_skills", []):
            if not SKILL_ID_RE.match(skill_id):
                continue
            path = os.path.join(SKILLS_DIR, f"{skill_id}.md")
            if os.path.isfile(path):
                count += 1
        return count


def create_skill(data):
    if not isinstance(data, dict):
        raise ValueError("Skill payload must be a JSON object")

    content = data.get("content")
    if not isinstance(content, str):
        raise ValueError("content must be a string")
    content = content.lstrip("\ufeff")

    name = data.get("name")
    if name is not None and not isinstance(name, str):
        raise ValueError("name must be a string")
    name = (name or "").strip()

    raw_id = data.get("id")
    if raw_id is not None and not isinstance(raw_id, str):
        raise ValueError("id must be a string")

    active_opt = data.get("active")
    if active_opt is not None and not isinstance(active_opt, bool):
        raise ValueError("active must be a boolean")

    with SKILLS_LOCK:
        ensure_starter_skills()
        parsed_preview = parse_skill_markdown(content, fallback_id="")

        if raw_id is not None and raw_id != "":
            skill_id = validate_skill_id(raw_id)
        else:
            slug_source = name or parsed_preview["name"]
            if not slug_source:
                raise ValueError("name or id is required")
            base_slug = slugify_skill_name(slug_source)
            skill_id = base_slug
            suffix = 2
            while os.path.exists(os.path.join(SKILLS_DIR, f"{skill_id}.md")):
                tail = f"-{suffix}"
                prefix = base_slug[:64 - len(tail)].rstrip("-_") or "skill"
                skill_id = f"{prefix}{tail}"
                suffix += 1

        stored_content = content
        if name and not parsed_preview["name"]:
            safe_name = _format_yaml_scalar(name)
            fm_match = FRONTMATTER_RE.match(content)
            if fm_match is not None:
                nl = "\r\n" if "\r\n" in content[:fm_match.end()] else "\n"
                first_nl = content.find("\n")
                insert_at = first_nl + 1
                stored_content = f"{content[:insert_at]}name: {safe_name}{nl}{content[insert_at:]}"
            else:
                stored_content = f"---\nname: {safe_name}\n---\n\n{content}"

        path = _skill_path(skill_id)
        _atomic_write_bytes(path, stored_content.encode("utf-8"))

        with CONFIG_LOCK:
            cfg = load_config()
            active_list = list(cfg.get("active_skills", []))
            if active_opt is True and skill_id not in active_list:
                active_list.append(skill_id)
                cfg["active_skills"] = active_list
                save_config(cfg)
            elif active_opt is False and skill_id in active_list:
                active_list = [s for s in active_list if s != skill_id]
                cfg["active_skills"] = active_list
                save_config(cfg)
            is_active = skill_id in cfg.get("active_skills", [])

        parsed = parse_skill_markdown(stored_content, fallback_id=skill_id)
        return {
            "id": skill_id,
            "name": parsed["name"],
            "description": parsed["description"],
            "content": stored_content,
            "active": is_active,
        }


def delete_skill(skill_id):
    validate_skill_id(skill_id)
    with SKILLS_LOCK:
        _SEEDED_DIRS.add(os.path.abspath(SKILLS_DIR))
        path = _skill_path(skill_id)
        if not os.path.isfile(path):
            return False
        os.unlink(path)
        with CONFIG_LOCK:
            cfg = load_config()
            active_list = cfg.get("active_skills", [])
            if skill_id in active_list:
                cfg["active_skills"] = [s for s in active_list if s != skill_id]
                save_config(cfg)
        return True


def _append_active_skills(base_prompt, cfg):
    parts = [base_prompt]
    active_ids = cfg.get("active_skills") or []
    if not active_ids:
        return base_prompt

    with SKILLS_LOCK:
        ensure_starter_skills()
        for skill_id in active_ids:
            if not isinstance(skill_id, str) or not SKILL_ID_RE.match(skill_id):
                continue
            path = os.path.join(SKILLS_DIR, f"{skill_id}.md")
            if not os.path.isfile(path):
                continue
            try:
                with open(path, "r", encoding="utf-8", errors="replace") as f:
                    raw = f.read()
            except OSError:
                continue
            parsed = parse_skill_markdown(raw, fallback_id=skill_id)
            if parsed["body"]:
                parts.append(f"### Skill: {parsed['name']}\n{parsed['body']}")

    return "\n\n".join(parts)


def _build_user_context_block(cfg):
    parts = []
    resume = (cfg.get("user_resume") or "").strip()
    jd = (cfg.get("job_description") or "").strip()
    if resume:
        parts.append(
            "### Резюме користувача (відповідай від першої особи, спираючись лише на ці факти)\n"
            + resume[:MAX_CONTEXT_CHARS]
        )
    if jd:
        parts.append(
            "### Опис вакансії (акцентуй на релевантних вимогах)\n" + jd[:MAX_CONTEXT_CHARS]
        )
    return "\n\n".join(parts)


def build_system_prompt(cfg):
    base = BASE_SYSTEM
    active = {s for s in (cfg.get("active_skills") or []) if isinstance(s, str)}
    if active & MATH_SKILL_IDS:
        base += _PLOT_INSTRUCTIONS
    context = _build_user_context_block(cfg)
    if context:
        base = base + "\n\n" + context
    return _append_active_skills(base, cfg)


def build_vision_system_prompt(cfg):
    return _append_active_skills(VISION_SYSTEM, cfg)


# ---------------------------------------------------------------------------
# Prompt formatting & model backends
# ---------------------------------------------------------------------------

def _extract_content_text(content):
    if content is None:
        return ""
    if isinstance(content, list):
        return " ".join(
            str(p.get("text", ""))
            for p in content
            if isinstance(p, dict) and p.get("text")
        )
    return str(content)


def to_prompt(messages):
    if not isinstance(messages, list):
        return str(messages or "")
    parts = []
    for m in messages:
        if not isinstance(m, dict):
            parts.append(f"[user]\n{m}")
            continue
        c = _extract_content_text(m.get("content"))
        role = m.get("role") or "user"
        parts.append(f"[{role}]\n{c}")
    return "\n\n".join(parts)


def _render_cli_template(tokens, values):
    def _sub(match):
        key = match.group(1)
        return values[key] if key in values else match.group(0)

    return [_CLI_PLACEHOLDER_RE.sub(_sub, tok) for tok in tokens]


def _run_cli_subprocess(cmd, stdin_text, engine_label):
    try:
        r = subprocess.run(
            cmd,
            input=stdin_text,
            capture_output=True,
            text=True,
            timeout=CLAUDE_TIMEOUT,
            cwd=BASE_DIR,
        )
    except subprocess.TimeoutExpired:
        raise BrainError(f"{engine_label} timed out after {CLAUDE_TIMEOUT}s", status=504)
    except FileNotFoundError:
        raise BrainError(f"{engine_label} binary not found: {cmd[0]}", status=502)
    except OSError as e:
        raise BrainError(f"Failed to execute {engine_label}: {e}", status=502)

    if r.returncode != 0:
        err = (r.stderr or r.stdout).strip()[:300] or f"{engine_label} exited with code {r.returncode}"
        raise BrainError(err, status=502)
    return r.stdout.strip()


def ask_cli(messages, cfg, system_prompt):
    engine_id = cfg.get("local_engine") or "claude"
    engine = LOCAL_ENGINES.get(engine_id)
    if not engine or engine["kind"] != "cli":
        raise BrainError(f"Unsupported CLI engine: {engine_id}", status=400)

    prompt = to_prompt(messages)
    combined_prompt = f"[SYSTEM]\n{system_prompt}\n\n{prompt}"
    m = (cfg.get("cli_model") or "").strip()
    label = engine["name"]

    if engine_id == "custom_cli":
        template = (cfg.get("custom_cli_cmd") or "").strip()
        if not template:
            raise BrainError("Custom CLI command is not configured (custom_cli_cmd)", status=400)
        try:
            raw_tokens = shlex.split(template)
        except ValueError as e:
            raise BrainError(f"Invalid custom_cli_cmd: {e}", status=400)
        if not raw_tokens:
            raise BrainError("Custom CLI command is empty", status=400)
        has_prompt = any("{prompt}" in tok for tok in raw_tokens)
        cmd = _render_cli_template(raw_tokens, {"prompt": combined_prompt, "model": m})
        stdin_text = None if has_prompt else combined_prompt
        return _run_cli_subprocess(cmd, stdin_text, label), m

    bin_path = _effective_cli_bin_for_exec(cfg)
    if not bin_path:
        raise BrainError(f"{label} binary is not configured", status=400)

    if engine_id == "claude":
        cmd = [
            bin_path,
            "-p",
            *(["--model", m] if m else []),
            "--append-system-prompt",
            system_prompt,
            "--tools",
            "",
        ]
        return _run_cli_subprocess(cmd, prompt, label), m

    if engine_id == "antigravity":
        cmd = [
            bin_path,
            "-p",
            *(["--model", m] if m else []),
            "--output-format",
            "text",
            "--disable-slash-commands",
        ]
        return _run_cli_subprocess(cmd, combined_prompt, label), m

    if engine_id in ("gemini", "qwen"):
        cmd = [
            bin_path,
            "-p",
            combined_prompt,
            *(["--model", m] if m else []),
            "--output-format",
            "text",
        ]
        return _run_cli_subprocess(cmd, None, label), m

    if engine_id == "codex":
        tmp = tempfile.NamedTemporaryFile(prefix="codex-last-", suffix=".txt", delete=False)
        out_path = tmp.name
        tmp.close()
        try:
            cmd = [
                bin_path,
                "exec",
                "--skip-git-repo-check",
                *(["--model", m] if m else []),
                "--output-last-message",
                out_path,
                "-",
            ]
            stdout_reply = _run_cli_subprocess(cmd, combined_prompt, label)
            file_reply = ""
            if os.path.isfile(out_path):
                try:
                    with open(out_path, "r", encoding="utf-8", errors="replace") as f:
                        file_reply = f.read().strip()
                except OSError:
                    file_reply = ""
            return (file_reply or stdout_reply), m
        finally:
            try:
                os.unlink(out_path)
            except OSError:
                pass

    raise BrainError(f"Unsupported CLI engine: {engine_id}", status=400)


def _parse_http_error_body(raw_text):
    try:
        data = json.loads(raw_text)
    except (ValueError, TypeError):
        return raw_text.strip()[:300]

    if isinstance(data, dict):
        err = data.get("error")
        if isinstance(err, dict) and err.get("message"):
            return str(err["message"]).strip()[:300]
        if isinstance(err, str) and err.strip():
            return err.strip()[:300]
        for key in ("message", "detail"):
            if data.get(key):
                return str(data[key]).strip()[:300]
    return raw_text.strip()[:300]


def _post_json(url, headers, payload, provider_label):
    body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
    req = urllib.request.Request(url, data=body, headers=headers, method="POST")
    ctx = _ssl_context() if url.startswith("https://") else None
    try:
        with urllib.request.urlopen(req, timeout=API_TIMEOUT, context=ctx) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
    except urllib.error.HTTPError as e:
        try:
            err_body = e.read().decode("utf-8", errors="replace")
        except Exception:
            err_body = ""
        finally:
            try:
                e.close()
            except Exception:
                pass
        detail = _parse_http_error_body(err_body) or e.reason or f"HTTP {e.code}"
        status = 504 if e.code == 504 else 502
        raise BrainError(
            f"{provider_label} API error ({e.code}): {detail}",
            status=status,
            upstream_code=e.code,
        )
    except (TimeoutError, socket.timeout):
        raise BrainError(f"{provider_label} API timed out after {API_TIMEOUT}s", status=504)
    except urllib.error.URLError as e:
        if isinstance(e.reason, (TimeoutError, socket.timeout)):
            raise BrainError(f"{provider_label} API timed out after {API_TIMEOUT}s", status=504)
        raise BrainError(f"Network error contacting {provider_label}: {e.reason}", status=502)

    try:
        return json.loads(raw)
    except json.JSONDecodeError:
        raise BrainError(f"Invalid JSON response from {provider_label}", status=502)


def _split_messages(messages, system_prompt):
    extra_system = []
    chat_messages = []
    items = messages if isinstance(messages, list) else [{"role": "user", "content": str(messages or "")}]
    for m in items:
        if not isinstance(m, dict):
            chat_messages.append({"role": "user", "content": str(m)})
            continue
        role = m.get("role") or "user"
        text = _extract_content_text(m.get("content"))
        if role in ("system", "developer"):
            if text.strip():
                extra_system.append(text.strip())
        else:
            chat_messages.append({"role": role, "content": text})

    combined_system = system_prompt
    if extra_system:
        combined_system = combined_system + "\n\n" + "\n\n".join(extra_system)

    return combined_system, chat_messages


def _normalize_base_url(base_url, suffixes=("/chat/completions",)):
    """Trim whitespace/trailing slashes and any endpoint suffix the user pasted into the base URL."""
    url = (base_url or "").strip().rstrip("/")
    changed = True
    while changed:
        changed = False
        for suffix in suffixes:
            if url.lower().endswith(suffix):
                url = url[: -len(suffix)].rstrip("/")
                changed = True
    return url


def _openai_request(base_url, model, messages, system_prompt, api_key="", extra_headers=None,
                    max_tokens=None, stream=False):
    combined_system, chat_messages = _split_messages(messages, system_prompt)
    url = f"{_normalize_base_url(base_url)}/chat/completions"
    oai_messages = [{"role": "system", "content": combined_system}] + chat_messages
    if not chat_messages:
        oai_messages.append({"role": "user", "content": ""})

    headers = {
        "Content-Type": "application/json",
        "User-Agent": "PluelyBrain/2.1",
    }
    if stream:
        headers["Accept"] = "text/event-stream"
    if api_key:
        headers["Authorization"] = f"Bearer {api_key}"
    if extra_headers:
        headers.update(extra_headers)

    payload = {
        "model": model,
        "messages": oai_messages,
    }
    if max_tokens:
        payload["max_tokens"] = int(max_tokens)
    if stream:
        payload["stream"] = True
    return url, headers, payload


def _ask_openai_compatible(base_url, model, messages, system_prompt, label, api_key="",
                           extra_headers=None, max_tokens=None):
    url, headers, payload = _openai_request(
        base_url, model, messages, system_prompt, api_key, extra_headers, max_tokens
    )
    data = _post_json(url, headers, payload, label)
    choices = data.get("choices") if isinstance(data, dict) else None
    if not isinstance(choices, list) or not choices:
        raise BrainError(f"Empty choices returned from {label}", status=502)
    msg = choices[0].get("message") if isinstance(choices[0], dict) else None
    if not isinstance(msg, dict):
        raise BrainError(f"Invalid message format returned from {label}", status=502)
    text = _extract_content_text(msg.get("content")).strip()
    if not text:
        text = _extract_content_text(msg.get("reasoning_content")).strip()
    return text


def _resolve_local_server(cfg):
    engine_id = cfg.get("local_engine") or "ollama"
    engine = LOCAL_ENGINES.get(engine_id)
    if not engine or engine["kind"] != "server":
        raise BrainError(f"Unsupported local server engine: {engine_id}", status=400)

    base_url = effective_local_base_url(cfg)
    if not base_url:
        raise BrainError(f"Local server URL is required for '{engine_id}'", status=400)

    model = (cfg.get("local_model") or "").strip()
    if not model:
        ok, discovered, err = fetch_local_models(engine_id, base_url, timeout=LOCAL_MODELS_TIMEOUT)
        if ok and discovered:
            model = discovered[0]
        else:
            reason = f" ({err})" if err else ""
            raise BrainError(
                f"No model selected or loaded on {engine['name']} at {base_url}{reason}. "
                f"Load/start a model or set local_model.",
                status=400,
            )
    return engine_id, base_url, model


def ask_local_server(messages, cfg, system_prompt, max_tokens=None):
    engine_id, base_url, model = _resolve_local_server(cfg)
    reply = _ask_openai_compatible(
        base_url=base_url,
        model=model,
        messages=messages,
        system_prompt=system_prompt,
        label=engine_id,
        api_key="",
        max_tokens=max_tokens,
    )
    return reply, model


def _resolve_api(cfg):
    provider = cfg.get("api_provider") or "deepseek"
    if provider not in PROVIDERS:
        raise BrainError(f"Unsupported API provider: {provider}", status=400)

    base_url = effective_base_url(cfg)
    model = effective_model(cfg)
    api_key = (cfg.get("api_key") or "").strip()

    if not base_url:
        raise BrainError(f"API base URL is required for provider '{provider}'", status=400)
    if provider != "custom" and not api_key:
        raise BrainError(f"API key is missing for provider '{provider}'", status=400)
    if not model:
        raise BrainError(f"Model name is required for provider '{provider}'", status=400)
    return provider, PROVIDERS[provider], base_url, model, api_key


def _anthropic_request(base_url, model, messages, system_prompt, api_key, max_tokens=None, stream=False):
    combined_system, chat_messages = _split_messages(messages, system_prompt)
    url = f"{_normalize_base_url(base_url, ('/messages',))}/messages"
    anthro_msgs = []
    for m in chat_messages:
        role = m["role"] if m["role"] in ("user", "assistant") else "user"
        anthro_msgs.append({"role": role, "content": m["content"]})
    if not anthro_msgs:
        anthro_msgs.append({"role": "user", "content": ""})

    headers = {
        "Content-Type": "application/json",
        "User-Agent": "PluelyBrain/2.1",
        "x-api-key": api_key,
        "anthropic-version": "2023-06-01",
    }
    payload = {
        "model": model,
        "max_tokens": int(max_tokens) if max_tokens else 8192,
        "system": combined_system,
        "messages": anthro_msgs,
    }
    if stream:
        payload["stream"] = True
    return url, headers, payload


def _provider_extra_headers(provider):
    if provider == "openrouter":
        return {"HTTP-Referer": "http://127.0.0.1", "X-Title": "Pluely Brain"}
    return None


def ask_api(messages, cfg, system_prompt, max_tokens=None):
    provider, provider_meta, base_url, model, api_key = _resolve_api(cfg)

    if provider_meta["protocol"] == "anthropic":
        url, headers, payload = _anthropic_request(
            base_url, model, messages, system_prompt, api_key, max_tokens
        )
        data = _post_json(url, headers, payload, provider)
        blocks = data.get("content") if isinstance(data, dict) else None
        if not isinstance(blocks, list):
            raise BrainError("Unexpected response format from Anthropic", status=502)
        texts = [
            str(b.get("text", ""))
            for b in blocks
            if isinstance(b, dict) and b.get("type") == "text"
        ]
        reply = "\n".join(t for t in texts if t).strip()
        if not reply:
            raise BrainError("Empty response from Anthropic", status=502)
        return reply, model

    reply = _ask_openai_compatible(
        base_url=base_url,
        model=model,
        messages=messages,
        system_prompt=system_prompt,
        label=provider,
        api_key=api_key,
        extra_headers=_provider_extra_headers(provider),
        max_tokens=max_tokens,
    )
    return reply, model


def ask_with_model(messages, cfg=None, system_prompt=None, max_tokens=None):
    if cfg is None:
        cfg = load_config()
    if system_prompt is None:
        system_prompt = build_system_prompt(cfg)
    if cfg.get("mode") == "api":
        return ask_api(messages, cfg, system_prompt, max_tokens=max_tokens)
    engine_id = cfg.get("local_engine") or "claude"
    engine = LOCAL_ENGINES.get(engine_id)
    if not engine:
        raise BrainError(f"Unsupported local engine: {engine_id}", status=400)
    if engine["kind"] == "server":
        return ask_local_server(messages, cfg, system_prompt, max_tokens=max_tokens)
    return ask_cli(messages, cfg, system_prompt)


# ---------------------------------------------------------------------------
# Streaming (token-by-token SSE)
# ---------------------------------------------------------------------------

def _iter_upstream_sse(url, headers, payload, label):
    """POST and yield decoded JSON objects from an upstream SSE stream (one per `data:` line)."""
    body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
    req = urllib.request.Request(url, data=body, headers=headers, method="POST")
    ctx = _ssl_context() if url.startswith("https://") else None
    try:
        resp = urllib.request.urlopen(req, timeout=API_TIMEOUT, context=ctx)
    except urllib.error.HTTPError as e:
        try:
            err_body = e.read().decode("utf-8", errors="replace")
        except Exception:
            err_body = ""
        finally:
            try:
                e.close()
            except Exception:
                pass
        detail = _parse_http_error_body(err_body) or e.reason or f"HTTP {e.code}"
        raise BrainError(
            f"{label} API error ({e.code}): {detail}",
            status=504 if e.code == 504 else 502,
            upstream_code=e.code,
        )
    except (TimeoutError, socket.timeout):
        raise BrainError(f"{label} API timed out after {API_TIMEOUT}s", status=504)
    except urllib.error.URLError as e:
        if isinstance(e.reason, (TimeoutError, socket.timeout)):
            raise BrainError(f"{label} API timed out after {API_TIMEOUT}s", status=504)
        raise BrainError(f"Network error contacting {label}: {e.reason}", status=502)

    try:
        with resp:
            for raw in resp:
                line = raw.decode("utf-8", errors="replace") if isinstance(raw, bytes) else str(raw)
                line = line.strip()
                if not line or line.startswith(":") or not line.startswith("data:"):
                    continue
                data = line[5:].strip()
                if data == "[DONE]":
                    return
                try:
                    yield json.loads(data)
                except json.JSONDecodeError:
                    continue
    except (TimeoutError, socket.timeout):
        raise BrainError(f"{label} stream timed out", status=504)
    except OSError as e:
        raise BrainError(f"{label} stream interrupted: {e}", status=502)


def _stream_openai_chunks(url, headers, payload, label):
    reasoning = []
    emitted = False
    for obj in _iter_upstream_sse(url, headers, payload, label):
        if not isinstance(obj, dict):
            continue
        if isinstance(obj.get("error"), dict):
            raise BrainError(f"{label} API error: {obj['error'].get('message', 'unknown')}", status=502)
        choices = obj.get("choices")
        if not isinstance(choices, list) or not choices or not isinstance(choices[0], dict):
            continue
        delta = choices[0].get("delta") or {}
        text = delta.get("content")
        if isinstance(text, str) and text:
            emitted = True
            yield text
        elif isinstance(delta.get("reasoning_content"), str):
            reasoning.append(delta["reasoning_content"])
    if not emitted and reasoning:
        yield "".join(reasoning)


def _stream_anthropic_chunks(url, headers, payload, label):
    for obj in _iter_upstream_sse(url, headers, payload, label):
        if not isinstance(obj, dict):
            continue
        kind = obj.get("type")
        if kind == "error":
            err = obj.get("error") or {}
            raise BrainError(f"{label} API error: {err.get('message', 'unknown')}", status=502)
        if kind == "content_block_delta":
            delta = obj.get("delta") or {}
            text = delta.get("text")
            if delta.get("type", "text_delta") == "text_delta" and isinstance(text, str) and text:
                yield text


def _stream_subprocess_chunks(cmd, stdin_text, engine_label, parse_line=None):
    """Run a CLI via Popen and yield output as it arrives.

    parse_line=None: yield raw stdout chunks. Otherwise parse_line(line) -> (text_or_None, final_or_None).
    """
    import codecs

    try:
        proc = subprocess.Popen(
            cmd,
            stdin=subprocess.PIPE if stdin_text is not None else subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            cwd=BASE_DIR,
        )
    except FileNotFoundError:
        raise BrainError(f"{engine_label} binary not found: {cmd[0]}", status=502)
    except OSError as e:
        raise BrainError(f"Failed to execute {engine_label}: {e}", status=502)

    timed_out = threading.Event()

    def _kill():
        timed_out.set()
        try:
            proc.kill()
        except OSError:
            pass

    timer = threading.Timer(CLAUDE_TIMEOUT, _kill)
    timer.daemon = True
    timer.start()

    stderr_buf = []
    err_thread = threading.Thread(
        target=lambda: stderr_buf.append(proc.stderr.read().decode("utf-8", errors="replace")),
        daemon=True,
    )
    err_thread.start()

    if stdin_text is not None:
        def _feed():
            try:
                proc.stdin.write(stdin_text.encode("utf-8"))
                proc.stdin.close()
            except (OSError, ValueError):
                pass
        threading.Thread(target=_feed, daemon=True).start()

    emitted = False
    final_text = ""
    try:
        if parse_line is None:
            decoder = codecs.getincrementaldecoder("utf-8")(errors="replace")
            while True:
                chunk = os.read(proc.stdout.fileno(), 4096)
                if not chunk:
                    break
                text = decoder.decode(chunk)
                if text:
                    emitted = True
                    yield text
            tail = decoder.decode(b"", final=True)
            if tail:
                emitted = True
                yield tail
        else:
            for raw in iter(proc.stdout.readline, b""):
                text, final = parse_line(raw.decode("utf-8", errors="replace").strip())
                if final:
                    final_text = final
                if text:
                    emitted = True
                    yield text
        proc.wait()
    finally:
        timer.cancel()
        if proc.poll() is None:
            try:
                proc.kill()
            except OSError:
                pass
        err_thread.join(timeout=1.0)
        for stream in (proc.stdout, proc.stderr):
            try:
                if stream is not None and not stream.closed:
                    stream.close()
            except (OSError, ValueError):
                pass

    if timed_out.is_set():
        raise BrainError(f"{engine_label} timed out after {CLAUDE_TIMEOUT}s", status=504)
    if proc.returncode != 0 and not emitted:
        err = ("".join(stderr_buf)).strip()[:300] or f"{engine_label} exited with code {proc.returncode}"
        raise BrainError(err, status=502)
    if not emitted and final_text:
        yield final_text


def _parse_claude_stream_line(line):
    """Parse one `claude --output-format stream-json` line -> (delta_text, final_result_text)."""
    if not line:
        return None, None
    try:
        obj = json.loads(line)
    except json.JSONDecodeError:
        return None, None
    if not isinstance(obj, dict):
        return None, None
    kind = obj.get("type")
    if kind == "stream_event":
        ev = obj.get("event") or {}
        if ev.get("type") == "content_block_delta":
            delta = ev.get("delta") or {}
            if delta.get("type") == "text_delta" and isinstance(delta.get("text"), str):
                return delta["text"], None
    elif kind == "result" and isinstance(obj.get("result"), str):
        return None, obj["result"]
    return None, None


def _stream_cli_chunks(messages, cfg, system_prompt):
    engine_id = cfg.get("local_engine") or "claude"
    engine = LOCAL_ENGINES.get(engine_id)
    if not engine or engine["kind"] != "cli":
        raise BrainError(f"Unsupported CLI engine: {engine_id}", status=400)

    prompt = to_prompt(messages)
    combined_prompt = f"[SYSTEM]\n{system_prompt}\n\n{prompt}"
    m = (cfg.get("cli_model") or "").strip()
    label = engine["name"]

    if engine_id == "custom_cli":
        template = (cfg.get("custom_cli_cmd") or "").strip()
        if not template:
            raise BrainError("Custom CLI command is not configured (custom_cli_cmd)", status=400)
        try:
            raw_tokens = shlex.split(template)
        except ValueError as e:
            raise BrainError(f"Invalid custom_cli_cmd: {e}", status=400)
        if not raw_tokens:
            raise BrainError("Custom CLI command is empty", status=400)
        has_prompt = any("{prompt}" in tok for tok in raw_tokens)
        cmd = _render_cli_template(raw_tokens, {"prompt": combined_prompt, "model": m})
        return _stream_subprocess_chunks(cmd, None if has_prompt else combined_prompt, label)

    bin_path = _effective_cli_bin_for_exec(cfg)
    if not bin_path:
        raise BrainError(f"{label} binary is not configured", status=400)

    if engine_id == "claude":
        cmd = [
            bin_path, "-p",
            *(["--model", m] if m else []),
            "--append-system-prompt", system_prompt,
            "--tools", "",
            "--output-format", "stream-json", "--verbose", "--include-partial-messages",
        ]
        return _stream_subprocess_chunks(cmd, prompt, label, parse_line=_parse_claude_stream_line)

    if engine_id == "antigravity":
        cmd = [
            bin_path, "-p",
            *(["--model", m] if m else []),
            "--output-format", "text",
            "--disable-slash-commands",
        ]
        return _stream_subprocess_chunks(cmd, combined_prompt, label)

    if engine_id in ("gemini", "qwen"):
        cmd = [
            bin_path, "-p", combined_prompt,
            *(["--model", m] if m else []),
            "--output-format", "text",
        ]
        return _stream_subprocess_chunks(cmd, None, label)

    # codex writes its final answer to a file; stdout carries session noise -> single-shot.
    def _single_shot():
        text, _ = ask_cli(messages, cfg, system_prompt)
        if text:
            yield text

    return _single_shot()


def stream_with_model(messages, cfg=None):
    """Return (model, iterator_of_text_chunks). Config/validation errors raise BrainError immediately."""
    if cfg is None:
        cfg = load_config()
    system_prompt = build_system_prompt(cfg)

    if cfg.get("mode") == "api":
        provider, meta, base_url, model, api_key = _resolve_api(cfg)
        if meta["protocol"] == "anthropic":
            url, headers, payload = _anthropic_request(
                base_url, model, messages, system_prompt, api_key, stream=True
            )
            return model, _stream_anthropic_chunks(url, headers, payload, provider)
        url, headers, payload = _openai_request(
            base_url, model, messages, system_prompt, api_key,
            _provider_extra_headers(provider), stream=True,
        )
        return model, _stream_openai_chunks(url, headers, payload, provider)

    engine_id = cfg.get("local_engine") or "claude"
    engine = LOCAL_ENGINES.get(engine_id)
    if not engine:
        raise BrainError(f"Unsupported local engine: {engine_id}", status=400)
    if engine["kind"] == "server":
        engine_id, base_url, model = _resolve_local_server(cfg)
        url, headers, payload = _openai_request(
            base_url, model, messages, system_prompt, "", None, stream=True
        )
        return model, _stream_openai_chunks(url, headers, payload, engine_id)
    return (cfg.get("cli_model") or "").strip(), _stream_cli_chunks(messages, cfg, system_prompt)


def ask(messages, cfg=None):
    reply, _ = ask_with_model(messages, cfg=cfg)
    return reply


# ---------------------------------------------------------------------------
# Vision / Screenshot solving
# ---------------------------------------------------------------------------

def _parse_vision_request(data):
    if not isinstance(data, dict):
        raise BrainError("JSON body must be an object", status=400)

    for field in ("image_base64", "mime_type", "ocr_text", "prompt", "context"):
        val = data.get(field)
        if val is not None and not isinstance(val, str):
            raise BrainError(f"{field} must be a string", status=400)

    mime_type = (data.get("mime_type") or "").strip() or "image/jpeg"
    if mime_type not in ("image/jpeg", "image/png"):
        raise BrainError("mime_type must be 'image/jpeg' or 'image/png'", status=400)

    raw_b64 = (data.get("image_base64") or "").strip()
    ocr_text = (data.get("ocr_text") or "").strip()
    prompt = (data.get("prompt") or "").strip()
    context = (data.get("context") or "").strip()

    if not raw_b64 and not ocr_text:
        raise BrainError("Either image_base64 or ocr_text is required", status=400)

    image_bytes = None
    clean_b64 = ""
    if raw_b64:
        compact_b64 = re.sub(r"\s+", "", raw_b64)
        try:
            image_bytes = base64.b64decode(compact_b64, validate=True)
        except (binascii.Error, ValueError):
            raise BrainError("Invalid base64 in image_base64", status=400)
        if not image_bytes:
            raise BrainError("image_base64 decoded to empty bytes", status=400)
        if len(image_bytes) > MAX_VISION_IMAGE_BYTES:
            raise BrainError(
                f"Decoded image exceeds maximum size of {MAX_VISION_IMAGE_BYTES} bytes",
                status=413,
            )
        clean_b64 = base64.b64encode(image_bytes).decode("ascii")

    return image_bytes, clean_b64, mime_type, ocr_text, prompt, context


def _build_vision_user_text(prompt, context="", ocr_text=""):
    base_q = (prompt or "").strip() or "Розв'яжи задачу або дай відповідь на питання зі скріншота."
    parts = [base_q]
    if context:
        parts.append(f"Контекст:\n{context}")
    if ocr_text:
        parts.append(f"Розпізнаний текст зі скріншота (OCR):\n{ocr_text}")
    return "\n\n".join(parts)


def _ask_openai_vision(base_url, model, sys_prompt, user_text, image_b64, mime_type, ocr_text, label, api_key="", extra_headers=None):
    url = f"{_normalize_base_url(base_url)}/chat/completions"
    headers = {
        "Content-Type": "application/json",
        "User-Agent": "PluelyBrain/2.2",
    }
    if api_key:
        headers["Authorization"] = f"Bearer {api_key}"
    if extra_headers:
        headers.update(extra_headers)

    def _call(user_content):
        payload = {
            "model": model,
            "messages": [
                {"role": "system", "content": sys_prompt},
                {"role": "user", "content": user_content},
            ],
        }
        data = _post_json(url, headers, payload, label)
        choices = data.get("choices") if isinstance(data, dict) else None
        if not isinstance(choices, list) or not choices:
            raise BrainError(f"Empty choices returned from {label}", status=502)
        msg = choices[0].get("message") if isinstance(choices[0], dict) else None
        if not isinstance(msg, dict):
            raise BrainError(f"Invalid message format returned from {label}", status=502)
        return _extract_content_text(msg.get("content")).strip()

    if image_b64:
        multimodal_content = [
            {"type": "text", "text": user_text},
            {"type": "image_url", "image_url": {"url": f"data:{mime_type};base64,{image_b64}"}},
        ]
        try:
            return _call(multimodal_content), True
        except BrainError as e:
            if e.upstream_code in (400, 422) and ocr_text:
                return _call(user_text), False
            raise

    return _call(user_text), False


def _ask_cli_vision(cfg, sys_prompt, user_text, image_bytes, mime_type, ocr_text):
    engine_id = cfg.get("local_engine") or "claude"
    engine = LOCAL_ENGINES.get(engine_id)
    if not engine or engine["kind"] != "cli":
        raise BrainError(f"Unsupported CLI engine: {engine_id}", status=400)

    if not image_bytes:
        reply, used_model = ask_cli([{"role": "user", "content": user_text}], cfg, sys_prompt)
        return reply, used_model, False

    m = (cfg.get("cli_model") or "").strip()
    label = engine["name"]
    ext = ".png" if mime_type == "image/png" else ".jpg"
    tmp_dir = tempfile.mkdtemp(prefix="pluely_shot_")
    img_path = os.path.join(tmp_dir, f"screenshot{ext}")
    try:
        with open(img_path, "wb") as f:
            f.write(image_bytes)

        if engine_id == "custom_cli":
            template = (cfg.get("custom_cli_cmd") or "").strip()
            if not template:
                raise BrainError("Custom CLI command is not configured (custom_cli_cmd)", status=400)
            try:
                raw_tokens = shlex.split(template)
            except ValueError as e:
                raise BrainError(f"Invalid custom_cli_cmd: {e}", status=400)
            if not raw_tokens:
                raise BrainError("Custom CLI command is empty", status=400)

            has_image = any("{image}" in tok for tok in raw_tokens)
            has_prompt = any("{prompt}" in tok for tok in raw_tokens)
            if not has_image and not ocr_text:
                raise BrainError(
                    "Custom CLI не має {image} у шаблоні та відсутній OCR-текст (ocr_text).",
                    status=400,
                )
            combined_prompt = f"[SYSTEM]\n{sys_prompt}\n\n{user_text}"
            cmd = _render_cli_template(
                raw_tokens,
                {"image": img_path, "prompt": combined_prompt, "model": m},
            )
            stdin_text = None if has_prompt else combined_prompt
            reply = _run_cli_subprocess(cmd, stdin_text, label)
            return reply, m, has_image

        bin_path = _effective_cli_bin_for_exec(cfg)
        if not bin_path:
            raise BrainError(f"{label} binary is not configured", status=400)

        if engine_id == "claude":
            cmd = [
                bin_path,
                "-p",
                *(["--model", m] if m else []),
                "--append-system-prompt",
                sys_prompt,
                "--allowedTools",
                "Read",
            ]
            stdin_text = f"Прочитай і проаналізуй зображення за шляхом: {img_path}\n\n{user_text}"
            reply = _run_cli_subprocess(cmd, stdin_text, label)
            return reply, m, True

        if engine_id == "antigravity":
            cmd = [
                bin_path,
                "-p",
                *(["--model", m] if m else []),
                "--output-format",
                "text",
                "--disable-slash-commands",
                "--add-dir",
                tmp_dir,
            ]
            stdin_text = f"[SYSTEM]\n{sys_prompt}\n\nЗображення: {img_path}\n{user_text}"
            reply = _run_cli_subprocess(cmd, stdin_text, label)
            return reply, m, True

        if engine_id in ("gemini", "qwen"):
            full_prompt = f"[SYSTEM]\n{sys_prompt}\n\n@{img_path}\n{user_text}"
            cmd = [
                bin_path,
                "-p",
                full_prompt,
                *(["--model", m] if m else []),
                "--output-format",
                "text",
            ]
            reply = _run_cli_subprocess(cmd, None, label)
            return reply, m, True

        if engine_id == "codex":
            out_path = os.path.join(tmp_dir, "codex-last.txt")
            cmd = [
                bin_path,
                "exec",
                "--skip-git-repo-check",
                *(["--model", m] if m else []),
                "-i",
                img_path,
                "--output-last-message",
                out_path,
                "-",
            ]
            stdin_text = f"[SYSTEM]\n{sys_prompt}\n\n{user_text}"
            stdout_reply = _run_cli_subprocess(cmd, stdin_text, label)
            file_reply = ""
            if os.path.isfile(out_path):
                try:
                    with open(out_path, "r", encoding="utf-8", errors="replace") as f:
                        file_reply = f.read().strip()
                except OSError:
                    file_reply = ""
            return (file_reply or stdout_reply), m, True

        raise BrainError(f"Unsupported CLI engine: {engine_id}", status=400)
    finally:
        shutil.rmtree(tmp_dir, ignore_errors=True)


def ask_vision(image_bytes, image_b64, mime_type, ocr_text, prompt, context, cfg=None):
    if cfg is None:
        cfg = load_config()
    sys_prompt = build_vision_system_prompt(cfg)
    user_text = _build_vision_user_text(prompt, context=context, ocr_text=ocr_text)

    if cfg.get("mode") == "api":
        provider = cfg.get("api_provider") or "deepseek"
        if provider not in PROVIDERS:
            raise BrainError(f"Unsupported API provider: {provider}", status=400)

        provider_meta = PROVIDERS[provider]
        base_url = effective_base_url(cfg)
        model = effective_model(cfg)
        api_key = (cfg.get("api_key") or "").strip()

        if not base_url:
            raise BrainError(f"API base URL is required for provider '{provider}'", status=400)
        if provider != "custom" and not api_key:
            raise BrainError(f"API key is missing for provider '{provider}'", status=400)
        if not model:
            raise BrainError(f"Model name is required for provider '{provider}'", status=400)

        if provider == "deepseek":
            if not ocr_text:
                raise BrainError(
                    "DeepSeek не підтримує зображення напряму — потрібен OCR-текст (ocr_text).",
                    status=400,
                )
            reply = _ask_openai_compatible(
                base_url=base_url,
                model=model,
                messages=[{"role": "user", "content": user_text}],
                system_prompt=sys_prompt,
                label=provider,
                api_key=api_key,
            )
            return reply, model, False

        if provider_meta["protocol"] == "anthropic":
            url = f"{_normalize_base_url(base_url, ('/messages',))}/messages"
            headers = {
                "Content-Type": "application/json",
                "User-Agent": "PluelyBrain/2.2",
                "x-api-key": api_key,
                "anthropic-version": "2023-06-01",
            }
            if image_b64:
                content = [
                    {
                        "type": "image",
                        "source": {
                            "type": "base64",
                            "media_type": mime_type,
                            "data": image_b64,
                        },
                    },
                    {"type": "text", "text": user_text},
                ]
                used_vision = True
            else:
                content = user_text
                used_vision = False

            payload = {
                "model": model,
                "max_tokens": 8192,
                "system": sys_prompt,
                "messages": [{"role": "user", "content": content}],
            }
            data = _post_json(url, headers, payload, provider)
            blocks = data.get("content") if isinstance(data, dict) else None
            if not isinstance(blocks, list):
                raise BrainError("Unexpected response format from Anthropic", status=502)
            texts = [
                str(b.get("text", ""))
                for b in blocks
                if isinstance(b, dict) and b.get("type") == "text"
            ]
            reply = "\n".join(t for t in texts if t).strip()
            if not reply:
                raise BrainError("Empty response from Anthropic", status=502)
            return reply, model, used_vision

        extra_headers = None
        if provider == "openrouter":
            extra_headers = {
                "HTTP-Referer": "http://127.0.0.1",
                "X-Title": "Pluely Brain",
            }
        reply, used_vision = _ask_openai_vision(
            base_url=base_url,
            model=model,
            sys_prompt=sys_prompt,
            user_text=user_text,
            image_b64=image_b64,
            mime_type=mime_type,
            ocr_text=ocr_text,
            label=provider,
            api_key=api_key,
            extra_headers=extra_headers,
        )
        return reply, model, used_vision

    # Local mode (CLI or local OpenAI-compatible server)
    engine_id = cfg.get("local_engine") or "claude"
    engine = LOCAL_ENGINES.get(engine_id)
    if not engine:
        raise BrainError(f"Unsupported local engine: {engine_id}", status=400)

    if engine["kind"] == "server":
        base_url = effective_local_base_url(cfg)
        if not base_url:
            raise BrainError(f"Local server URL is required for '{engine_id}'", status=400)
        model = (cfg.get("local_model") or "").strip()
        if not model:
            ok, discovered, err = fetch_local_models(engine_id, base_url, timeout=LOCAL_MODELS_TIMEOUT)
            if ok and discovered:
                model = discovered[0]
            else:
                reason = f" ({err})" if err else ""
                raise BrainError(
                    f"No model selected or loaded on {engine['name']} at {base_url}{reason}. "
                    f"Load/start a model or set local_model.",
                    status=400,
                )
        reply, used_vision = _ask_openai_vision(
            base_url=base_url,
            model=model,
            sys_prompt=sys_prompt,
            user_text=user_text,
            image_b64=image_b64,
            mime_type=mime_type,
            ocr_text=ocr_text,
            label=engine_id,
            api_key="",
        )
        return reply, model, used_vision

    return _ask_cli_vision(cfg, sys_prompt, user_text, image_bytes, mime_type, ocr_text)


# ---------------------------------------------------------------------------
# HTTP Server
# ---------------------------------------------------------------------------

LOOPBACK_HOSTS = {"127.0.0.1", "localhost", "::1"}


def _is_loopback_url(url):
    try:
        return urllib.parse.urlsplit(url).hostname in LOOPBACK_HOSTS
    except ValueError:
        return False


class H(BaseHTTPRequestHandler):
    def parse_request(self):
        """Reject requests that a web page could send.

        Binding to 127.0.0.1 does not keep browsers out: any open site can POST here, and
        /v1/test and /v1/config accept a command to run. Native clients send no Origin.
        """
        if not super().parse_request():
            return False
        origin = self.headers.get("Origin")
        if (
            not _is_loopback_url("//" + self.headers.get("Host", ""))  # DNS rebinding
            or (origin is not None and not _is_loopback_url(origin))
            or self.headers.get("Sec-Fetch-Site") == "cross-site"
        ):
            self.close_connection = True
            self._send_error(403, "Forbidden: only local clients are allowed")
            return False
        return True

    def _send(self, code, obj):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        try:
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def _send_error(self, code, message):
        self._send(code, {"error": {"message": message}})

    def _sse_write(self, payload):
        data = payload if isinstance(payload, str) else json.dumps(payload, ensure_ascii=False)
        self.wfile.write(f"data: {data}\n\n".encode("utf-8"))
        self.wfile.flush()

    def _stream_chat(self, msgs, cfg):
        """OpenAI-compatible SSE stream. Errors before the first chunk become normal JSON errors."""
        try:
            model, chunks = stream_with_model(msgs, cfg=cfg)
            first = next(chunks, None)
        except BrainError as e:
            self._send_error(e.status, str(e))
            return
        except Exception as e:
            self._send_error(502, str(e))
            return

        model_name = model or effective_model(cfg)

        def frame(delta, finish=None):
            return {
                "id": "brain",
                "object": "chat.completion.chunk",
                "model": model_name,
                "choices": [{"index": 0, "delta": delta, "finish_reason": finish}],
            }

        try:
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream; charset=utf-8")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Connection", "close")
            self.send_header("X-Accel-Buffering", "no")
            self.end_headers()
            self.close_connection = True
            self._sse_write(frame({"role": "assistant"}))
            try:
                if first is not None:
                    self._sse_write(frame({"content": first}))
                    for piece in chunks:
                        if piece:
                            self._sse_write(frame({"content": piece}))
            except (BrokenPipeError, ConnectionResetError):
                raise
            except Exception as e:
                self._sse_write({"error": {"message": str(e)}})
            self._sse_write(frame({}, "stop"))
            self._sse_write("[DONE]")
        except (BrokenPipeError, ConnectionResetError):
            close = getattr(chunks, "close", None)
            if close:
                close()

    def _read_json_body(self, allow_empty=False):
        try:
            n = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            self._send_error(400, "Invalid Content-Length")
            return None
        if n < 0:
            self._send_error(400, "Invalid Content-Length")
            return None
        if n > MAX_BODY_BYTES:
            self._send_error(413, "Request body too large")
            return None

        raw = self.rfile.read(n) if n > 0 else b""
        if not raw:
            if allow_empty:
                return {}
            raw = b"{}"
        try:
            data = json.loads(raw)
        except (json.JSONDecodeError, UnicodeDecodeError) as e:
            msg = e.msg if isinstance(e, json.JSONDecodeError) else str(e)
            self._send_error(400, f"Invalid JSON: {msg}")
            return None

        if not isinstance(data, dict):
            self._send_error(400, "JSON body must be an object")
            return None
        return data

    def _route_path(self):
        return urllib.parse.urlsplit(self.path).path

    def do_GET(self):
        path = self._route_path()
        if path == "/":
            cfg = load_config()
            self._send(200, {
                "ok": True,
                "mode": cfg["mode"],
                "provider": effective_provider(cfg),
                "model": effective_model(cfg),
                "active_skills_count": count_active_skills(cfg),
                "onboarding_done": bool(cfg.get("onboarding_done", False)),
                "cli_available": is_local_engine_available(cfg),
            })
            return

        if path == "/v1/config":
            cfg = load_config()
            self._send(200, public_config(cfg))
            return

        if path == "/v1/local/engines":
            cfg = load_config()
            self._send(200, {"engines": list_local_engines(cfg)})
            return

        if path == "/v1/skills":
            self._send(200, {"skills": list_skills()})
            return

        self._send_error(404, "Not found")

    def do_PUT(self):
        path = self._route_path()
        if path != "/v1/config":
            self._send_error(404, "Not found")
            return

        data = self._read_json_body()
        if data is None:
            return

        try:
            updated = update_config(data)
        except ValueError as e:
            self._send_error(400, str(e))
            return
        except OSError as e:
            self._send_error(500, f"Failed to save config: {e}")
            return

        self._send(200, public_config(updated))

    def do_DELETE(self):
        path = self._route_path()
        prefix = "/v1/skills/"
        if not path.startswith(prefix):
            self._send_error(404, "Not found")
            return

        skill_id = urllib.parse.unquote(path[len(prefix):])
        try:
            deleted = delete_skill(skill_id)
        except ValueError as e:
            self._send_error(400, str(e))
            return
        except OSError as e:
            self._send_error(500, f"Failed to delete skill: {e}")
            return

        if not deleted:
            self._send_error(404, f"Skill not found: {skill_id}")
            return

        self._send(200, {"ok": True, "id": skill_id})

    def do_POST(self):
        path = self._route_path()

        if path == "/v1/local/models":
            data = self._read_json_body(allow_empty=True)
            if data is None:
                return
            cfg = load_config()
            engine_id = data.get("engine")
            if engine_id is None or engine_id == "":
                engine_id = cfg.get("local_engine", "ollama")
            if not isinstance(engine_id, str) or engine_id not in LOCAL_ENGINES:
                self._send_error(400, f"Invalid local engine: {engine_id!r}")
                return
            base_url = data.get("base_url")
            if base_url is not None and not isinstance(base_url, str):
                self._send_error(400, "base_url must be a string")
                return
            if not (base_url or "").strip():
                if cfg.get("local_engine") == engine_id and cfg.get("local_base_url"):
                    base_url = cfg["local_base_url"]
                else:
                    base_url = LOCAL_ENGINES[engine_id]["default_url"]

            ok, models, err = fetch_local_models(engine_id, base_url, timeout=LOCAL_MODELS_TIMEOUT)
            if ok:
                self._send(200, {"ok": True, "models": models})
            else:
                self._send(200, {"ok": False, "error": err or "Unavailable", "models": []})
            return

        if path == "/v1/skills":
            data = self._read_json_body()
            if data is None:
                return
            try:
                skill = create_skill(data)
            except ValueError as e:
                self._send_error(400, str(e))
                return
            except OSError as e:
                self._send_error(500, f"Failed to save skill: {e}")
                return
            self._send(201, skill)
            return

        if path == "/v1/test":
            data = self._read_json_body(allow_empty=True)
            if data is None:
                return

            # Candidate config (unsaved) is merged over the saved one in memory only.
            cfg = load_config()
            override = data.get("config")
            if override is None:
                override = data.get("candidate")
            if override is not None:
                try:
                    cfg = apply_config_patch(cfg, override)
                except ValueError as e:
                    self._send_error(400, str(e))
                    return

            prompt = data.get("prompt")
            if prompt is None:
                prompt = "Ping"
            elif not isinstance(prompt, str):
                self._send_error(400, "prompt must be a string")
                return

            t0 = time.monotonic()
            try:
                reply, used_model = ask_with_model(
                    [{"role": "user", "content": prompt}],
                    cfg=cfg,
                    system_prompt=PING_SYSTEM,
                    max_tokens=PING_MAX_TOKENS,
                )
                latency_ms = int((time.monotonic() - t0) * 1000)
                self._send(200, {
                    "ok": True,
                    "reply": reply,
                    "latency_ms": latency_ms,
                    "model": used_model or effective_model(cfg),
                })
            except Exception as e:
                latency_ms = int((time.monotonic() - t0) * 1000)
                self._send(200, {
                    "ok": False,
                    "error": explain_error(e, cfg),
                    "latency_ms": latency_ms,
                })
            return

        if path == "/v1/vision":
            data = self._read_json_body()
            if data is None:
                return
            try:
                image_bytes, image_b64, mime_type, ocr_text, prompt, context = _parse_vision_request(data)
                cfg = load_config()
                answer, used_model, used_vision = ask_vision(
                    image_bytes=image_bytes,
                    image_b64=image_b64,
                    mime_type=mime_type,
                    ocr_text=ocr_text,
                    prompt=prompt,
                    context=context,
                    cfg=cfg,
                )
            except BrainError as e:
                self._send_error(e.status, str(e))
                return
            except Exception as e:
                self._send_error(502, str(e))
                return

            self._send(200, {
                "ok": True,
                "answer": answer,
                "model": used_model or effective_model(cfg),
                "used_vision": bool(used_vision),
            })
            return

        if path == "/v1/chat/completions":
            data = self._read_json_body()
            if data is None:
                return

            msgs = data.get("messages")
            if msgs is None:
                msgs = [{"role": "user", "content": data.get("prompt", "")}]

            cfg = load_config()
            if data.get("stream") is True:
                self._stream_chat(msgs, cfg)
                return
            try:
                text, used_model = ask_with_model(msgs, cfg=cfg)
            except BrainError as e:
                self._send_error(e.status, str(e))
                return
            except Exception as e:  # keep server alive
                self._send_error(502, str(e))
                return

            self._send(200, {
                "id": "brain",
                "object": "chat.completion",
                "model": used_model or effective_model(cfg),
                "choices": [{
                    "index": 0,
                    "finish_reason": "stop",
                    "message": {"role": "assistant", "content": text},
                }],
            })
            return

        self._send_error(404, "Not found")

    def log_message(self, *a):
        pass


if __name__ == "__main__":
    ensure_starter_skills()
    cfg = load_config()
    print(
        f"brain on http://127.0.0.1:{PORT} mode={cfg['mode']} "
        f"provider={effective_provider(cfg)} model={effective_model(cfg)}",
        flush=True,
    )
    server = ReusableThreadingHTTPServer(("127.0.0.1", PORT), H)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
