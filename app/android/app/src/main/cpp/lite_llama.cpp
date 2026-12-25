// Lite Agent native GGUF engine: llama.cpp JNI, PocketPal-style.
// Model runs in-process (mmap), no Ubuntu/PRoot. One model at a
// time, one generation at a time; stop flag checked per token.
#include <jni.h>
#include <android/log.h>

#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>

#include "llama.h"

#define TAG "LiteLlama"

namespace {

std::mutex g_mu;
std::mutex g_log_mu;  // alada: log callback load er lock er vitorei ashe
llama_model *g_model = nullptr;
llama_context *g_ctx = nullptr;
std::string g_model_path;
std::string g_log;  // last llama.cpp log lines, for real errors
std::atomic<bool> g_stop{false};
std::atomic<bool> g_generating{false};
bool g_backend_ready = false;
std::atomic<bool> g_loaded{false};

void log_cb(ggml_log_level level, const char *text, void *) {
    if (!text) return;
    __android_log_print(level >= GGML_LOG_LEVEL_ERROR ? ANDROID_LOG_ERROR
                                                      : ANDROID_LOG_INFO,
                        TAG, "%s", text);
    std::lock_guard<std::mutex> lock(g_log_mu);
    g_log += text;
    if (g_log.size() > 8192) g_log.erase(0, g_log.size() - 8192);
}

std::string log_tail() {
    std::lock_guard<std::mutex> lock(g_log_mu);
    return g_log;
}

void ensure_backend() {
    if (g_backend_ready) return;
    llama_log_set(log_cb, nullptr);
    llama_backend_init();
    g_backend_ready = true;
}

void free_locked() {
    g_loaded = false;
    if (g_ctx) { llama_free(g_ctx); g_ctx = nullptr; }
    if (g_model) { llama_model_free(g_model); g_model = nullptr; }
    g_model_path.clear();
}

std::string jstr(JNIEnv *env, jstring s) {
    if (!s) return {};
    const char *c = env->GetStringUTFChars(s, nullptr);
    std::string out = c ? c : "";
    if (c) env->ReleaseStringUTFChars(s, c);
    return out;
}

jstring to_jstr(JNIEnv *env, const std::string &s) {
    return env->NewStringUTF(s.c_str());
}

std::string meta_str(const char *key) {
    char buf[512];
    int32_t n = llama_model_meta_val_str(g_model, key, buf, sizeof(buf));
    return n > 0 ? std::string(buf, std::min<size_t>(n, sizeof(buf) - 1)) : "";
}

std::string json_escape(const std::string &s) {
    std::string out;
    for (char c : s) {
        switch (c) {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (static_cast<unsigned char>(c) < 0x20) {
                    char b[8];
                    snprintf(b, sizeof(b), "\\u%04x", c);
                    out += b;
                } else out += c;
        }
    }
    return out;
}

}  // namespace

extern "C" {

// Returns JSON metadata, or "ERROR: <real llama.cpp log>".
JNIEXPORT jstring JNICALL
Java_com_diganto_liteagent_LlamaNative_nativeLoad(
        JNIEnv *env, jobject, jstring jpath, jint n_ctx, jint n_threads) {
    ensure_backend();
    const std::string path = jstr(env, jpath);
    std::lock_guard<std::mutex> lock(g_mu);
    if (g_model && g_model_path == path && g_ctx &&
        static_cast<int>(llama_n_ctx(g_ctx)) == n_ctx) {
        return to_jstr(env, "{\"already\":true}");
    }
    free_locked();
    { std::lock_guard<std::mutex> ll(g_log_mu); g_log.clear(); }

    llama_model_params mp = llama_model_default_params();
    mp.load_mode = LLAMA_LOAD_MODE_MMAP;  // low RAM, PocketPal-style
    mp.n_gpu_layers = 0;
    g_model = llama_model_load_from_file(path.c_str(), mp);
    if (!g_model) {
        return to_jstr(env, "ERROR: model load fail (llama.cpp):\n" + log_tail());
    }

    llama_context_params cp = llama_context_default_params();
    cp.n_ctx = static_cast<uint32_t>(n_ctx);
    cp.n_batch = 512;
    cp.n_ubatch = 256;  // phone-safe compute buffer
    cp.n_seq_max = 1;
    cp.n_threads = n_threads;
    cp.n_threads_batch = n_threads;
    cp.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_AUTO;
    g_ctx = llama_init_from_model(g_model, cp);
    if (!g_ctx) {
        std::string err = "ERROR: context banano gelo na (ctx " +
                          std::to_string(n_ctx) +
                          ", RAM kom hote pare):\n" + log_tail();
        free_locked();
        return to_jstr(env, err);
    }
    g_model_path = path;
    g_loaded = true;

    char desc[256] = {0};
    llama_model_desc(g_model, desc, sizeof(desc));
    const std::string arch = meta_str("general.architecture");
    char json[2048];
    snprintf(json, sizeof(json),
             "{\"desc\":\"%s\",\"arch\":\"%s\",\"name\":\"%s\","
             "\"params\":%llu,\"size\":%llu,\"n_ctx_train\":%d,"
             "\"n_ctx\":%u,\"vocab\":%d}",
             json_escape(desc).c_str(), json_escape(arch).c_str(),
             json_escape(meta_str("general.name")).c_str(),
             static_cast<unsigned long long>(llama_model_n_params(g_model)),
             static_cast<unsigned long long>(llama_model_size(g_model)),
             llama_model_n_ctx_train(g_model), llama_n_ctx(g_ctx),
             llama_vocab_n_tokens(llama_model_get_vocab(g_model)));
    return to_jstr(env, json);
}

JNIEXPORT void JNICALL
Java_com_diganto_liteagent_LlamaNative_nativeUnload(JNIEnv *, jobject) {
    g_stop = true;
    std::lock_guard<std::mutex> lock(g_mu);
    free_locked();
}

JNIEXPORT jboolean JNICALL
Java_com_diganto_liteagent_LlamaNative_nativeIsLoaded(JNIEnv *, jobject) {
    // No lock: ping platform thread theke ashe, load er somoy
    // block hole UI ANR lage.
    return g_loaded ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jstring JNICALL
Java_com_diganto_liteagent_LlamaNative_nativeLoadedPath(JNIEnv *env, jobject) {
    std::unique_lock<std::mutex> lock(g_mu, std::try_to_lock);
    if (!lock.owns_lock()) return to_jstr(env, "(loading)");
    return to_jstr(env, g_model_path);
}

JNIEXPORT void JNICALL
Java_com_diganto_liteagent_LlamaNative_nativeStop(JNIEnv *, jobject) {
    g_stop = true;
}

// Blocking generation on the caller's thread (Kotlin executor).
// callback: TokenCallback.onToken(String) per piece.
// Returns JSON stats, or "ERROR: ...".
JNIEXPORT jstring JNICALL
Java_com_diganto_liteagent_LlamaNative_nativeGenerate(
        JNIEnv *env, jobject, jobjectArray jroles, jobjectArray jcontents,
        jint max_tokens, jfloat temp, jfloat top_p, jint top_k,
        jfloat repeat_penalty, jobject callback) {
    ensure_backend();
    llama_model *model;
    llama_context *ctx;
    {
        std::lock_guard<std::mutex> lock(g_mu);
        model = g_model;
        ctx = g_ctx;
    }
    if (!model || !ctx) return to_jstr(env, "ERROR: model load kora nai");
    if (g_generating.exchange(true))
        return to_jstr(env, "ERROR: ekta generation cholche, wait koro");
    struct Guard { ~Guard() { g_generating = false; } } guard;
    g_stop = false;

    const int n_msg = env->GetArrayLength(jroles);
    std::vector<std::string> roles, contents;
    std::vector<llama_chat_message> chat;
    for (int i = 0; i < n_msg; i++) {
        roles.push_back(jstr(env, static_cast<jstring>(
                env->GetObjectArrayElement(jroles, i))));
        contents.push_back(jstr(env, static_cast<jstring>(
                env->GetObjectArrayElement(jcontents, i))));
    }
    for (int i = 0; i < n_msg; i++)
        chat.push_back({roles[i].c_str(), contents[i].c_str()});

    // Model's own chat template first, ChatML fallback.
    std::string prompt;
    const char *tmpl = llama_model_chat_template(model, nullptr);
    if (tmpl) {
        size_t total = 0;
        for (auto &c : contents) total += c.size() + 64;
        std::vector<char> buf(total * 2 + 1024);
        int32_t n = llama_chat_apply_template(
                tmpl, chat.data(), chat.size(), true, buf.data(),
                static_cast<int32_t>(buf.size()));
        if (n > static_cast<int32_t>(buf.size())) {
            buf.resize(n + 1);
            n = llama_chat_apply_template(
                    tmpl, chat.data(), chat.size(), true, buf.data(),
                    static_cast<int32_t>(buf.size()));
        }
        if (n > 0) prompt.assign(buf.data(), n);
    }
    if (prompt.empty()) {
        for (int i = 0; i < n_msg; i++)
            prompt += "<|im_start|>" + roles[i] + "\n" + contents[i] +
                      "<|im_end|>\n";
        prompt += "<|im_start|>assistant\n";
    }

    const llama_vocab *vocab = llama_model_get_vocab(model);
    std::vector<llama_token> tokens(prompt.size() + 16);
    int32_t n_tok = llama_tokenize(
            vocab, prompt.c_str(), static_cast<int32_t>(prompt.size()),
            tokens.data(), static_cast<int32_t>(tokens.size()), true, true);
    if (n_tok < 0) {
        tokens.resize(-n_tok);
        n_tok = llama_tokenize(
                vocab, prompt.c_str(), static_cast<int32_t>(prompt.size()),
                tokens.data(), static_cast<int32_t>(tokens.size()), true, true);
    }
    if (n_tok <= 0)
        return to_jstr(env, "ERROR: prompt tokenize fail:\n" + log_tail());
    tokens.resize(n_tok);

    const int n_ctx = static_cast<int>(llama_n_ctx(ctx));
    const int reserve = std::min(max_tokens, 512);
    if (n_tok > n_ctx - reserve) {  // keep head + tail, drop middle
        const int keep_head = 128;
        const int keep_tail = n_ctx - reserve - keep_head;
        if (keep_tail <= 0)
            return to_jstr(env, "ERROR: context khub choto, ctx baraw");
        std::vector<llama_token> trimmed(tokens.begin(),
                                         tokens.begin() + keep_head);
        trimmed.insert(trimmed.end(), tokens.end() - keep_tail, tokens.end());
        tokens = trimmed;
        n_tok = static_cast<int>(tokens.size());
    }

    jclass cb_class = env->GetObjectClass(callback);
    jmethodID on_token = env->GetMethodID(
            cb_class, "onToken", "(Ljava/lang/String;)V");
    if (!on_token) {
        // GetMethodID fail hole exception PENDING thake; clear na
        // korle porer sob JNI call vange ar return e Kotlin e
        // 'no non-static method onToken' throw hoy (v1.8.2 bug,
        // R8 callback rename kore disilo). Clear kore clear error dao.
        env->ExceptionClear();
        return to_jstr(env,
                "ERROR: token callback khuje pawa gelo na (onToken) "
                "- app build er R8 keep rule problem");
    }
    auto emit = [&](const std::string &piece) {
        if (!on_token || piece.empty()) return;
        jstring js = env->NewStringUTF(piece.c_str());
        env->CallVoidMethod(callback, on_token, js);
        env->DeleteLocalRef(js);
        if (env->ExceptionCheck()) env->ExceptionClear();
    };

    llama_memory_clear(llama_get_memory(ctx), true);
    const auto t0 = std::chrono::steady_clock::now();
    for (int i = 0; i < n_tok; i += 256) {
        if (g_stop) return to_jstr(env, "{\"stopped\":true,\"tokens\":0}");
        const int chunk = std::min(256, n_tok - i);
        llama_batch batch = llama_batch_get_one(tokens.data() + i, chunk);
        if (llama_decode(ctx, batch) != 0)
            return to_jstr(env, "ERROR: prompt decode fail:\n" + log_tail());
        // Progress marker (Dart token hisebe ney na): first token
        // ashar age user jeno dekhe model kaj korche.
        emit(std::string("\x01PROMPT:") + std::to_string(i + chunk) +
             "/" + std::to_string(n_tok));
    }
    const double prompt_ms = std::chrono::duration<double, std::milli>(
            std::chrono::steady_clock::now() - t0).count();

    llama_sampler *smpl = llama_sampler_chain_init(
            llama_sampler_chain_default_params());
    if (repeat_penalty > 1.0f)
        llama_sampler_chain_add(smpl, llama_sampler_init_penalties(
                llama_vocab_n_tokens(vocab), 64, repeat_penalty, 0.0f, 0.0f));
    if (temp <= 0.0f) {
        llama_sampler_chain_add(smpl, llama_sampler_init_greedy());
    } else {
        if (top_k > 0)
            llama_sampler_chain_add(smpl, llama_sampler_init_top_k(top_k));
        if (top_p < 1.0f)
            llama_sampler_chain_add(smpl, llama_sampler_init_top_p(top_p, 1));
        llama_sampler_chain_add(smpl, llama_sampler_init_temp(temp));
        llama_sampler_chain_add(smpl, llama_sampler_init_dist(
                static_cast<uint32_t>(
                        std::chrono::steady_clock::now()
                                .time_since_epoch().count())));
    }

    const auto t_gen = std::chrono::steady_clock::now();
    int generated = 0;
    bool stopped = false;
    std::string pending;  // ordhek UTF-8 buffer
    const int limit = std::min(max_tokens, n_ctx - n_tok - 1);
    for (int i = 0; i < limit; i++) {
        if (g_stop) { stopped = true; break; }
        llama_token tok = llama_sampler_sample(smpl, ctx, -1);
        if (llama_vocab_is_eog(vocab, tok)) break;
        char piece[256];
        int32_t pn = llama_token_to_piece(vocab, tok, piece, sizeof(piece),
                                          0, false);
        if (pn > 0) {
            // Token piece majhe majhe ordhek UTF-8 (Bangla) —
            // NewStringUTF te vanga byte dile garbled/crash.
            // Pura character na asha porjonto buffer e rakho.
            pending.append(piece, std::min<int32_t>(pn, sizeof(piece)));
            // Proper UTF-8 scan: incomplete sequence buffer e thake,
            // invalid byte replacement char hoy (garbled text na).
            std::string out;
            size_t i = 0;
            while (i < pending.size()) {
                unsigned char c = pending[i];
                size_t need = c < 0x80 ? 1 : (c & 0xE0) == 0xC0 ? 2
                              : (c & 0xF0) == 0xE0 ? 3
                              : (c & 0xF8) == 0xF0 ? 4 : 0;
                if (need == 0) { out += "\xEF\xBF\xBD"; i++; continue; }
                if (i + need > pending.size()) break;  // ordhek, wait
                bool ok = true;
                for (size_t k = 1; k < need; k++)
                    if ((static_cast<unsigned char>(pending[i + k]) & 0xC0) != 0x80)
                        ok = false;
                if (!ok) { out += "\xEF\xBF\xBD"; i++; continue; }
                out.append(pending, i, need);
                i += need;
            }
            pending.erase(0, i);
            if (!out.empty()) emit(out);
        }
        generated++;
        llama_batch batch = llama_batch_get_one(&tok, 1);
        if (llama_decode(ctx, batch) != 0) break;
    }
    llama_sampler_free(smpl);
    const double gen_ms = std::chrono::duration<double, std::milli>(
            std::chrono::steady_clock::now() - t_gen).count();
    const double tok_s = gen_ms > 0 ? generated * 1000.0 / gen_ms : 0;
    std::string tail = generated == 0 ? log_tail() : "";
    if (tail.size() > 800) tail = tail.substr(tail.size() - 800);
    char json[2048];
    snprintf(json, sizeof(json),
             "{\"tokens\":%d,\"prompt_tokens\":%d,\"tok_s\":%.2f,"
             "\"prompt_ms\":%.0f,\"stopped\":%s,\"log\":\"%s\"}",
             generated, n_tok, tok_s, prompt_ms,
             stopped ? "true" : "false", json_escape(tail).c_str());
    return to_jstr(env, json);
}

}  // extern "C"
