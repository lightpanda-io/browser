<!-- Terjemahan dari README.md pada commit b35a01a5fe997201d0a603d2e0a2f7dd491598e1. Jika ada perbedaan, versi bahasa Inggris adalah acuan utama. -->
<p align="center">
  <a href="https://lightpanda.io"><img src="https://cdn.lightpanda.io/assets/images/logo/lpd-logo.png" alt="Logo" height=170></a>
</p>
<h1 align="center">Lightpanda Browser</h1>
<p align="center">
  <a href="README.md">English</a> | <a href="README.id.md">Bahasa Indonesia</a>
</p>
<p align="center">
<strong>Headless browser yang dibangun dari awal untuk agen AI dan otomasi.</strong><br>
Bukan fork Chromium. Bukan tambalan WebKit. Browser baru, ditulis dengan Zig.<br>
16x lebih ringan dan 9x lebih cepat daripada Chromium.
</p>

<div align="center">

[![Lisensi](https://img.shields.io/github/license/lightpanda-io/browser)](https://github.com/lightpanda-io/browser/blob/main/LICENSE)
[![Ikuti di Twitter](https://img.shields.io/twitter/follow/lightpanda_io)](https://twitter.com/lightpanda_io)
[![Bintang GitHub](https://img.shields.io/github/stars/lightpanda-io/browser)](https://github.com/lightpanda-io/browser)
[![Discord](https://img.shields.io/discord/1391984864894521354?style=flat-square&label=discord)](https://discord.gg/K63XeymfB5)

</div>
<div align="center">

[<img width="350px" alt="Waktu eksekusi: Lightpanda 9x lebih cepat daripada headless Chrome" src="https://cdn.lightpanda.io/assets/images/github/execution-time-v2.svg">
](https://github.com/lightpanda-io/demo)
&emsp;
[<img width="350px" alt="Memori puncak: Lightpanda memakai memori 16x lebih sedikit daripada headless Chrome" src="https://cdn.lightpanda.io/assets/images/github/memory-frame-v2.svg">
](https://github.com/lightpanda-io/demo)
</div>

## Benchmark

Meminta 933 halaman web asli melalui jaringan pada instance AWS EC2 m5.large.
Lihat [detail benchmark](https://github.com/lightpanda-io/demo/blob/main/BENCHMARKS.md#crawler-benchmark).

| Metrik | Lightpanda | Headless Chrome | Perbedaan |
| :---- | :---- | :---- | :---- |
| Memori (puncak, 100 halaman) | 123MB | 2GB | ~16x lebih sedikit |
| Waktu eksekusi (100 halaman) | 5s | 46s | ~9x lebih cepat |

## Mulai cepat

> [!TIP]
> Bekerja dari Claude Code, Codex, Cursor, atau coding agent lain? Tambahkan
> [skill Lightpanda](https://github.com/lightpanda-io/agent-skill): agen akan
> menginstal Lightpanda dan memilih antarmuka yang tepat (MCP, `fetch`, CDP,
> atau mode agen).
>
> ```console
> npx skills add lightpanda-io/agent-skill
> ```

### Instalasi

Di Linux atau macOS, atau Windows melalui [WSL2](https://lightpanda.io/docs/run-locally/installation/one-liner#windows--wsl2), instal rilis terbaru:
```console
curl -fsSL https://pkg.lightpanda.io/install.sh | bash
```

Atau instal nightly build, atau kunci versi [rilis](https://github.com/lightpanda-io/browser/releases) tertentu dengan `bash -s <version>`:
```console
curl -fsSL https://pkg.lightpanda.io/install.sh | bash -s nightly
```

Cara lain untuk menginstal Lightpanda:

- [Homebrew](https://lightpanda.io/docs/run-locally/installation/package-managers#homebrew)
- [Debian/Ubuntu (APT)](https://lightpanda.io/docs/run-locally/installation/package-managers#debianubuntu)
- [Arch Linux (AUR)](https://lightpanda.io/docs/run-locally/installation/package-managers#arch-linux-user-repository)
- [Nix](https://lightpanda.io/docs/run-locally/installation/package-managers#nix)
- [npm](https://lightpanda.io/docs/run-locally/installation/package-managers#npm), untuk proyek Node.js
- [pip](https://lightpanda.io/docs/guides/use-python), untuk proyek Python
- [Docker](https://lightpanda.io/docs/run-locally/installation/docker)
- Binary di GitHub: [rilis terbaru](https://github.com/lightpanda-io/browser/releases/latest) atau [nightly build](https://github.com/lightpanda-io/browser/releases/tag/nightly)
- [Build dari source](#build-dari-source)

Lihat [persyaratan sistem](https://lightpanda.io/docs/run-locally/installation/system-requirements).

### Ambil isi URL

```console
./lightpanda fetch --obey-robots --dump html --log-format pretty  --log-level info https://demo-browser.lightpanda.io/campfire-commerce/
```

Anda dapat memakai `--dump markdown` untuk langsung mengubah halaman menjadi
markdown, atau `--dump png > page.png` dan `--dump pdf > page.pdf` untuk
rendering halaman yang hanya berisi teks. `--dump structured_data` mencetak
JSON-LD, OpenGraph, Twitter card, meta, dan tag link halaman sebagai JSON,
seperti tool `structuredData` di MCP. `--wait-until`, `--wait-ms`,
`--wait-selector`, dan `--wait-script` tersedia untuk mengatur waktu tunggu
sebelum isi halaman diambil.

### Jalankan server CDP

```console
./lightpanda serve --obey-robots --log-format pretty  --log-level info --host 127.0.0.1 --port 9222
```

Untuk mendengarkan pada socket Unix-domain (khusus pemilik, mode 0600), bukan
TCP:

```console
./lightpanda serve --unix-socket /run/user/1000/lightpanda.sock
```

Setelah server CDP berjalan, Anda dapat menjalankan script Puppeteer dengan
mengatur `browserWSEndpoint`.

<details>
<summary>Contoh script Puppeteer</summary>

```js
import puppeteer from 'puppeteer-core';

// use browserWSEndpoint to pass the Lightpanda's CDP server address.
const browser = await puppeteer.connect({
  browserWSEndpoint: "ws://127.0.0.1:9222",
});

// The rest of your script remains the same.
const context = await browser.createBrowserContext();
const frame = await context.newPage();

// Dump all the links from the frame.
await frame.goto('https://demo-browser.lightpanda.io/amiibo/', {waitUntil: "networkidle0"});

const links = await frame.evaluate(() => {
  return Array.from(document.querySelectorAll('a')).map(row => {
    return row.getAttribute('href');
  });
});

console.log(links);

await frame.close();
await context.close();
await browser.disconnect();
```
</details>

#### Jalankan server WebDriver BiDi

Pakai `--protocol webdriver` untuk mengaktifkan dukungan BiDi.
Anda dapat menjalankan CDP dan BiDi sekaligus dengan
`--protocol webdriver --protocol cdp`.

```console
./lightpanda serve --obey-robots --log-format pretty  --log-level info --host 127.0.0.1 --port 9222 --protocol webdriver
```

### Mode agen

`lightpanda agent` memungkinkan Anda mengendalikan browser dengan agen bawaan.
Jelaskan yang Anda inginkan dalam bahasa Inggris biasa atau dengan slash
command, lalu agen akan mengendalikan browser: membuka halaman, mengklik alur,
mengisi formulir, dan mengambil data terstruktur. Anggap saja ini robot yang
Anda arahkan untuk memakai web, bukan chatbot untuk diajak mengobrol.

Karena agen berjalan di dalam proses yang sama dengan browser, setiap tool
call adalah operasi langsung. Anda tetap mendapatkan keunggulan kecepatan dan
memori Lightpanda.

Hasil sesi agen adalah
[PandaScript](https://lightpanda.io/docs/usage/pandascript): JavaScript biasa
dengan sejumlah kecil primitive browser bawaan yang dibangun langsung ke dalam
Lightpanda. Jalankan `/save` untuk mengekspornya dari sesi yang sedang
berjalan, lalu putar ulang dengan `lightpanda run <script>.js`. Script bersifat
deterministik dan tidak memakai token, jadi Anda dapat membuat prototipe dengan
LLM lalu mengirim hasilnya ke production tanpa model saat runtime.

Mode ini mendukung Anthropic, OpenAI, Gemini, Google Vertex AI, Mistral,
Hugging Face, gateway multi-model [Vercel AI Gateway](https://vercel.com/ai-gateway)
dan [OpenRouter](https://openrouter.ai) (satu key untuk ratusan model),
endpoint apa pun yang kompatibel dengan OpenAI melalui `OPENAI_BASE_URL`,
model lokal melalui Ollama, llama.cpp, atau [LLMD](https://zml.ai/llmd), serta
OpenAI Codex dengan langganan ChatGPT sebagai pengganti API key (jalankan
`/provider codex` di REPL untuk masuk). Anda juga dapat menjalankannya tanpa
LLM dengan `--no-llm`, yang akan membuka REPL. Lihat
[dokumentasi agen](https://lightpanda.io/docs/usage/agent) untuk referensi
lengkapnya.

```console
./lightpanda agent                                    # auto-detects API key from env
./lightpanda agent --task "top story on news.ycombinator.com?"
./lightpanda agent --no-llm                           # basic REPL, no LLM
./lightpanda run session.js                           # run a recorded script
cat session.js | ./lightpanda run -                   # ...or pipe one in via stdin
./lightpanda agent --provider gemini --task "..."     # force a specific provider
./lightpanda agent --list-models                      # models available for the detected provider
VERTEX_API_KEY=... ./lightpanda agent --provider vertex             # Vertex AI, express mode
GOOGLE_CLOUD_PROJECT=my-proj ./lightpanda agent --provider vertex   # Vertex AI, token via gcloud auth
AI_GATEWAY_API_KEY=... ./lightpanda agent --provider vercel --model moonshotai/kimi-k2   # any model behind Vercel AI Gateway
OPENROUTER_API_KEY=... ./lightpanda agent --provider openrouter --model anthropic/claude-sonnet-5   # any model behind OpenRouter
OPENAI_BASE_URL=https://my-gateway/v1 OPENAI_API_KEY=... ./lightpanda agent            # any OpenAI-compatible server
```

### MCP bawaan dan skill

Server MCP berkomunikasi melalui MCP JSON-RPC 2.0 lewat stdio.

Tambahkan ke konfigurasi MCP Anda:
```json
{
  "mcpServers": {
    "lightpanda": {
      "command": "/path/to/lightpanda",
      "args": ["mcp"]
    }
  }
}
```

Agar definisi tool tidak memenuhi context client, tampilkan hanya tool yang
Anda butuhkan dengan `--tools goto,tree,click`. Perintah
`lightpanda mcp --list-tools` mencetak semua nama tool dalam format tersebut.

#### Transport HTTP dan sesi independen

Untuk melayani beberapa agen dari satu proses, jalankan server MCP melalui HTTP,
bukan stdio, dengan memberinya port (tambahkan `--host x.x.x.x` untuk menentukan
interface tempat server mendengarkan):

```bash
lightpanda mcp --port 9223
```

Client mengirim POST JSON-RPC ke `http://host:9223/mcp`. Setiap koneksi
diarahkan ke **sesi browsing**-nya sendiri — halaman, cookie, dan memorinya
sendiri — sehingga agen tidak lagi saling menimpa halaman:

- Client yang melakukan `initialize` tanpa header `Mcp-Session-Id` akan diberi
  sesi baru; id-nya dikembalikan dalam header `Mcp-Session-Id` pada respons.
  Kirim id tersebut pada request berikutnya agar tetap berada di sesi yang sama
  (**isolasi**).
- Dua agen yang mengirim `Mcp-Session-Id` yang **sama** berbagi satu browsing
  context (**berbagi** — misalnya alur kerja tempat beberapa agen mengerjakan
  halaman yang sama).
- Tool `session_new`, `session_list`, dan `session_close` mengelola sesi secara
  eksplisit. Mengirim `DELETE /mcp` dengan `Mcp-Session-Id` akan menutup sesi
  tersebut.

Tool `run` menjalankan [PandaScript](https://lightpanda.io/docs/usage/pandascript)
di sesi pemanggil, sama seperti `lightpanda run`, lalu mengembalikan output
console dan nilai yang dikembalikan script. Tool ini menerima source sebagai
`script`, atau `path` file yang ditulis oleh `save`. Halaman yang dibuka script
ditutup saat script selesai; cookie dan storage tetap ada, jadi login tetap
berlaku pada `run` berikutnya. Parameter opsional `timeout` dalam milidetik
(default 60000) menghentikan script yang macet. Backend dapat mengendalikan
Lightpanda dengan satu POST:
```bash
curl -s http://127.0.0.1:9223/mcp -H 'Content-Type: application/json' -d '{
  "jsonrpc": "2.0", "id": 1, "method": "tools/call",
  "params": { "name": "run", "arguments": { "script":
    "const page = new Page();\nawait page.goto(\"https://example.com\");\nreturn page.extract({ title: \"title\", links: [\"a\"] });" } }
}'
```

[Baca dokumentasi lengkap](https://lightpanda.io/docs/usage/mcp)

Skill tersedia di [lightpanda-io/agent-skill](https://github.com/lightpanda-io/agent-skill).

### Completion shell

`lightpanda completion <bash | fish | zsh>` mencetak script completion untuk
perintah, flag, dan nilainya:

```console
lightpanda completion fish > ~/.config/fish/completions/lightpanda.fish
lightpanda completion bash > ~/.local/share/bash-completion/completions/lightpanda
lightpanda completion zsh > ~/.zfunc/_lightpanda  # with fpath=(~/.zfunc $fpath) before compinit
```

### Telemetri

Secara default, Lightpanda mengumpulkan dan mengirim telemetri penggunaan.
Fitur ini dapat dimatikan dengan mengatur environment variable
`LIGHTPANDA_DISABLE_TELEMETRY=true`. Anda dapat membaca kebijakan privasi
Lightpanda di: [https://lightpanda.io/privacy-policy](https://lightpanda.io/privacy-policy).

### Core dump

Atur `LIGHTPANDA_DISABLE_CORE_DUMP` (ke nilai apa pun) untuk menekan core dump
saat crash dengan mengosongkan soft `RLIMIT_CORE` saat startup.

## Status

Berikut fitur utama yang sudah kami implementasikan.
Untuk detail lengkap, lihat [hasil Web Platform Tests](https://perf.lightpanda.io/wpt).

- [x] CORS
- [x] HTTP loader ([Libcurl](https://curl.se/libcurl/))
- [x] Parser HTML ([html5ever](https://github.com/servo/html5ever))
- [x] Pohon DOM
- [x] Dukungan JavaScript ([v8](https://v8.dev/))
- [x] DOM API
- [x] Ajax
  - [x] XHR API
  - [x] Fetch API
- [x] Dump DOM dan Markdown
- [x] Server CDP/websockets
- [x] Klik
- [x] Formulir input
- [x] Cookie
- [x] Header HTTP kustom
- [x] Dukungan proxy
- [x] Intersepsi jaringan
- [x] Menghormati `robots.txt` dengan opsi `--obey-robots`
- [x] CDP dan WebDriver BiDi
- [x] Adblocker
- [x] Layout yang dibangun untuk agen (masih terus ditingkatkan)

## Build dari source

### Prasyarat

Lightpanda ditulis dengan [Zig](https://ziglang.org/) `0.17.0`. Anda harus
menginstal versi yang tepat agar dapat mem-build proyek ini.

Lightpanda juga bergantung pada
[v8](https://chromium.googlesource.com/v8/v8.git),
[Libcurl](https://curl.se/libcurl/), dan [html5ever](https://github.com/servo/html5ever).

Untuk **Linux berbasis Debian/Ubuntu**:

```
sudo apt install xz-utils ca-certificates \
    pkg-config libglib2.0-dev \
    clang make curl git
```
`pkg-config` dan `libglib2.0-dev` hanya dibutuhkan untuk mem-build V8 dari
source (lihat di bawah).
Anda juga perlu [menginstal Rust](https://rust-lang.org/tools/install/).

Untuk sistem dengan [**Nix**](https://nixos.org/download/), Anda dapat memakai
devShell.
```
nix develop
```

Untuk **macOS**, Anda membutuhkan cmake dan [Rust](https://rust-lang.org/tools/install/).
```
brew install cmake
```

### Build dan jalankan

Jalankan `make download-v8` sekali terlebih dahulu untuk mengambil arsip V8
prebuilt; `make` dan `zig build` sama-sama akan memakainya. Tanpa langkah ini,
atau pada platform yang tidak memiliki arsip yang diterbitkan (unduhan akan
gagal), build akan mengompilasi V8 dari source, yang membutuhkan waktu beberapa
menit. Lihat [CONTRIBUTING.md](CONTRIBUTING.md#skip-the-v8-source-build) untuk
detailnya.

Lalu build seluruh browser dengan `make build`, atau `make build-dev` untuk
lingkungan debug.

Namun, Anda dapat langsung memakai perintah zig: `zig build run`.

#### Sematkan snapshot v8

Lightpanda memakai snapshot v8. `make build` mem-build dan menyematkannya.
Dengan `zig build` biasa, snapshot dibuat saat startup, kecuali Anda
menyematkannya dengan perintah berikut:

Buat snapshot.
```
zig build snapshot_creator -- src/snapshot.bin
```

Build menggunakan binary snapshot.
```
zig build -Dsnapshot_path=../../snapshot.bin
```

Lihat [#1279](https://github.com/lightpanda-io/browser/pull/1279) untuk detail
lebih lanjut.

## Pengujian

### Unit test

Anda dapat menguji Lightpanda dengan menjalankan `make test`.

```bash
make test                                       # Run all tests
make test F="server"                            # Filter by substring
TEST_FILTER="WebApi: #selector_all" make test   # Filter main + subtest (separator: #)
TEST_VERBOSE=true make test
TEST_FAIL_FIRST=true make test
METRICS=true make test                          # Capture allocation/duration metrics as JSON
TEST_JOBS=1 make test                           # Run in one process (default: one per CPU up to 16, or 1 when filtered)
```

### End-to-end test

Untuk menjalankan end-to-end test, Anda perlu meng-clone [repository
demo](https://github.com/lightpanda-io/demo) ke direktori `../demo`.

Anda harus menginstal [kebutuhan node untuk
demo](https://github.com/lightpanda-io/demo?tab=readme-ov-file#dependencies-1).

Anda juga perlu menginstal [Go](https://go.dev) > v1.24.

```
make end2end
```

### Web Platform Tests

Lightpanda diuji terhadap [Web Platform
Tests](https://web-platform-tests.org/) yang terstandardisasi.

Kami memakai [fork](https://github.com/lightpanda-io/wpt/tree/fork) yang
menyertakan `testharnessreport.js` kustom
([tautan](https://github.com/lightpanda-io/wpt/blob/fork/resources/testharnessreport.js)).
Hasilnya [diterbitkan](https://perf.lightpanda.io/wpt) setiap hari.

Sebagai referensi, Anda dapat menjalankan test case WPT dengan browser Anda
melalui [wpt.live](https://wpt.live).

#### Konfigurasi server HTTP WPT

Untuk menjalankan pengujian, Anda harus meng-clone repository, mengonfigurasi
host kustom, dan membuat file `MANIFEST.json`.

Clone repository dengan branch `fork`.
```
git clone -b fork --depth=1 git@github.com:lightpanda-io/wpt.git
```

Masuk ke direktori `wpt/`.

Instal domain kustom di `/etc/hosts` Anda.
```
./wpt make-hosts-file | sudo tee -a /etc/hosts
```

Buat `MANIFEST.json`.
```
./wpt manifest
```

Lihat [panduan penyiapan
WPT](https://web-platform-tests.org/running-tests/from-local-system.html) untuk
detailnya.

#### Jalankan test suite WPT

Runner [Go](https://go.dev) eksternal disediakan oleh repository
[github.com/lightpanda-io/demo/](https://github.com/lightpanda-io/demo/),
di dalam direktori `wptrunner/`.
Anda perlu meng-clone proyek tersebut terlebih dahulu.

Pertama, jalankan server HTTP WPT dari direktori clone `wpt/` Anda.
```
./wpt serve
```

Jalankan browser Lightpanda.

```
zig build -Dwpt_extensions run -- serve \
    --ws-max-concurrent 64 \
    --insecure-disable-tls-host-verification \
    --load-resources iframe \
    --load-resources image \
    --load-resources worker \
    --load-resources stylesheet
```

Lalu Anda dapat menjalankan wptrunner dari direktori clone demo:
```
cd wptrunner && go run .
```

Atau satu test tertentu:
```
cd wptrunner && go run . Node-childNodes.html
```

Perintah `wptrunner` menerima opsi `--summary` dan `--json` untuk mengubah
output.
Juga opsi `--concurrency` untuk menentukan batas konkurensi.

Untuk memeriksa satu test case tanpa runner, `fetch --dump wpt` mencetak
hasilnya sebagai JSON: status harness, ringkasan lulus/gagal, dan kasus yang
tidak lulus. Perintah ini mengandalkan `testharnessreport.js` dari fork.

```
zig build -Dwpt_extensions run -- fetch \
    --insecure-disable-tls-host-verification \
    --load-resources worker \
    --load-resources iframe \
    --dump wpt \
    --wait-script "window.report && report.complete" \
    "http://web-platform.test:8000/dom/nodes/Node-childNodes.html"
```

:warning: Menjalankan seluruh test suite akan membutuhkan waktu lama. Dalam
kasus ini, sebaiknya build dalam mode `releaseFast` agar pengujian lebih cepat.

```
zig build -Dwpt_extensions -Doptimize=fast run -- serve ...
```

## Berkontribusi

Lihat [CONTRIBUTING.md](https://github.com/lightpanda-io/browser/blob/main/CONTRIBUTING.md) untuk panduannya.
Anda harus menandatangani [CLA](CLA.md) kami selama proses pull request.
- [Discord](https://discord.gg/K63XeymfB5)

## Mengapa Lightpanda?

### Eksekusi JavaScript wajib untuk web modern

Request HTTP sederhana dulu sudah cukup untuk otomasi web. Sekarang tidak lagi.
JavaScript kini menggerakkan sebagian besar web:

- Ajax, Single Page App, infinite loading, pencarian instan
- Framework JS: React, Vue, Angular, dan lainnya

### Chrome bukan alat yang tepat

Menjalankan browser desktop lengkap di server memang bisa, tetapi tidak
berskala dengan baik. Chrome dalam ratusan atau ribuan instance itu mahal:

- Berat di RAM dan CPU
- Sulit dikemas, di-deploy, dan dipelihara dalam skala besar
- Banyak fitur tidak diperlukan dalam mode headless

### Lightpanda dibangun untuk performa

Mendukung JavaScript dengan performa nyata berarti membangun dari awal, bukan
mem-fork Chromium:

- Tidak berbasis Chromium, Blink, atau WebKit
- Ditulis dengan Zig, bahasa low-level dengan kontrol memori eksplisit
- Melihat halaman seperti yang dibutuhkan agen, bukan seperti manusia
