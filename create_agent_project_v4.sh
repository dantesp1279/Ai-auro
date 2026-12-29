#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="${1:-AutonomousAgentApp}"
MAIN="$PROJECT_DIR/app/src/main"
PKG="$MAIN/java/com/example/agent"
CPP="$MAIN/cpp"
# Коммит llama.cpp, под API которого написан agent_jni.cpp
LLAMA_COMMIT="b580dc116e822c85138c7dfcfc396ec60645cb23"

if [ -e "$PROJECT_DIR" ]; then
    echo "Папка $PROJECT_DIR уже существует. Удалите её или укажите другое имя." >&2
    exit 1
fi
mkdir -p "$PKG" "$CPP"

cat << 'EOF' > "$PROJECT_DIR/settings.gradle.kts"
pluginManagement {
    repositories { google(); mavenCentral(); gradlePluginPortal() }
}
dependencyResolutionManagement {
    repositories { google(); mavenCentral() }
}
rootProject.name = "AutonomousAgentApp"
include(":app")
EOF

cat << 'EOF' > "$PROJECT_DIR/build.gradle.kts"
plugins {
    id("com.android.application") version "8.7.3" apply false
    id("org.jetbrains.kotlin.android") version "2.0.21" apply false
}
EOF

cat << 'EOF' > "$PROJECT_DIR/gradle.properties"
android.useAndroidX=true
org.gradle.jvmargs=-Xmx2g -Dfile.encoding=UTF-8
EOF

cat << 'EOF' > "$PROJECT_DIR/app/build.gradle.kts"
plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

android {
    namespace = "com.example.agent"
    compileSdk = 35

    defaultConfig {
        applicationId = "com.example.agent"
        minSdk = 26
        targetSdk = 35
        versionCode = 1
        versionName = "1.0"
        ndk { abiFilters += "arm64-v8a" }
        externalNativeBuild { cmake { arguments += "-DCMAKE_BUILD_TYPE=Release" } }
    }
    externalNativeBuild { cmake { path = file("src/main/cpp/CMakeLists.txt") } }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }
}

dependencies {
    implementation("androidx.core:core-ktx:1.13.1")
    implementation("androidx.appcompat:appcompat:1.7.0")
    implementation("androidx.lifecycle:lifecycle-runtime-ktx:2.8.6")
    implementation("androidx.work:work-runtime-ktx:2.9.0")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.8.1")
}
EOF

cat << 'EOF' > "$MAIN/AndroidManifest.xml"
<manifest xmlns:android="http://schemas.android.com/apk/res/android">
    <uses-permission android:name="android.permission.INTERNET" />
    <uses-permission android:name="android.permission.RECORD_AUDIO" />
    <!-- Без этого на Android 11+ не видны другие приложения и движок речи -->
    <queries>
        <intent>
            <action android:name="android.intent.action.MAIN" />
            <category android:name="android.intent.category.LAUNCHER" />
        </intent>
        <intent>
            <action android:name="android.intent.action.TTS_SERVICE" />
        </intent>
    </queries>

    <application
        android:name=".AgentApp"
        android:largeHeap="true"
        android:label="Agent Runtime"
        android:theme="@style/Theme.AppCompat.DayNight.NoActionBar">
        <activity
            android:name=".MainActivity"
            android:configChanges="orientation|screenSize|keyboardHidden"
            android:windowSoftInputMode="adjustResize"
            android:exported="true">
            <intent-filter>
                <action android:name="android.intent.action.MAIN" />
                <category android:name="android.intent.category.LAUNCHER" />
            </intent-filter>
        </activity>
    </application>
</manifest>
EOF

cat << 'EOF' > "$PKG/Memory.kt"
package com.example.agent

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper

data class Message(val id: Long, val role: String, val content: String)

/** kind: fact — о пользователе; rule — как себя вести; skill — как решать тип задач. */
data class Knowledge(val id: Long, val kind: String, val text: String, val score: Int, val active: Boolean)

/** Поиск по пересечению основ слов: не требует отдельной модели эмбеддингов. */
object TextMatch {
    fun stems(s: String): Set<String> =
        s.lowercase().split(Regex("[^\\p{L}\\p{N}]+")).filter { it.length > 2 }.map { it.take(5) }.toSet()

    fun similarity(a: Set<String>, b: Set<String>): Float =
        if (a.isEmpty() || b.isEmpty()) 0f else a.intersect(b).size.toFloat() / a.union(b).size
}

class Memory(context: Context) : SQLiteOpenHelper(context, "agent_memory.db", null, 4) {

    override fun onCreate(db: SQLiteDatabase) {
        db.execSQL(
            "CREATE TABLE IF NOT EXISTS messages (id INTEGER PRIMARY KEY AUTOINCREMENT, " +
                "role TEXT NOT NULL, content TEXT NOT NULL, timestamp INTEGER NOT NULL, reflected INTEGER DEFAULT 0)"
        )
        db.execSQL(
            "CREATE TABLE IF NOT EXISTS knowledge (id INTEGER PRIMARY KEY AUTOINCREMENT, " +
                "kind TEXT NOT NULL, text TEXT NOT NULL, score INTEGER DEFAULT 0, " +
                "active INTEGER DEFAULT 1, updated_at INTEGER NOT NULL)"
        )
    }

    private fun tableExists(db: SQLiteDatabase, table: String): Boolean =
        db.rawQuery("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", arrayOf(table)).use { it.moveToFirst() }

    private fun columnExists(db: SQLiteDatabase, table: String, column: String): Boolean =
        db.rawQuery("PRAGMA table_info($table)", null).use { c ->
            val nameIndex = c.getColumnIndex("name")
            nameIndex >= 0 && generateSequence { if (c.moveToNext()) c.getString(nameIndex) else null }.any { it == column }
        }

    override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) {
        onCreate(db)
        // Переносим старые факты только если исходная таблица и нужные поля существуют.
        if (oldVersion < 3 && tableExists(db, "facts") &&
            columnExists(db, "facts", "content") && columnExists(db, "facts", "updated_at")) {
            db.execSQL("INSERT INTO knowledge (kind, text, updated_at) " +
                "SELECT 'fact', content, updated_at FROM facts WHERE content IS NOT NULL AND TRIM(content) <> ''")
        }
    }

    fun saveMessage(role: String, content: String) {
        writableDatabase.insert("messages", null, ContentValues().apply {
            put("role", role)
            put("content", content)
            put("timestamp", System.currentTimeMillis())
        })
    }

    private fun messages(sql: String): List<Message> = buildList {
        readableDatabase.rawQuery(sql, null).use { c ->
            while (c.moveToNext()) add(Message(c.getLong(0), c.getString(1), c.getString(2)))
        }
    }

    fun recent(limit: Int) =
        messages("SELECT id, role, content FROM messages ORDER BY id DESC LIMIT $limit").reversed()

    fun unreflected(limit: Int) =
        messages("SELECT id, role, content FROM messages WHERE reflected = 0 ORDER BY id LIMIT $limit")

    fun markReflected(ids: List<Long>) {
        if (ids.isNotEmpty())
            writableDatabase.execSQL("UPDATE messages SET reflected = 1 WHERE id IN (${ids.joinToString(",")})")
    }

    fun all(): List<Knowledge> = buildList {
        readableDatabase.rawQuery(
            "SELECT id, kind, text, score, active FROM knowledge ORDER BY active DESC, score DESC, updated_at DESC", null
        ).use { c ->
            while (c.moveToNext())
                add(Knowledge(c.getLong(0), c.getString(1), c.getString(2), c.getInt(3), c.getInt(4) == 1))
        }
    }

    /** Добавляет знание, если похожего ещё нет. Отключённое повторно не появляется. */
    @Synchronized
    fun learn(kind: String, text: String): Boolean {
        val stems = TextMatch.stems(text)
        if (stems.isEmpty()) return false
        if (all().any { it.kind == kind && TextMatch.similarity(stems, TextMatch.stems(it.text)) > 0.7f }) return false
        writableDatabase.insert("knowledge", null, ContentValues().apply {
            put("kind", kind)
            put("text", text)
            put("updated_at", System.currentTimeMillis())
        })
        return true
    }

    fun relevant(query: String): List<Knowledge> {
        val q = TextMatch.stems(query)
        val active = all().filter { it.active }
        val rules = active.filter { it.kind == "rule" }.take(6)
        val others = active.filter { it.kind != "rule" }
            .map { it to TextMatch.stems(it.text).intersect(q).size }
            .filter { it.second > 0 }
            .sortedByDescending { it.second * 10 + it.first.score }
            .take(6)
            .map { it.first }
        return rules + others
    }

    /** Естественный отбор: оценки пользователя усиливают или отключают знания. */
    fun rate(ids: List<Long>, delta: Int) {
        if (ids.isEmpty()) return
        val list = ids.joinToString(",")
        writableDatabase.execSQL("UPDATE knowledge SET score = score + $delta WHERE id IN ($list)")
        writableDatabase.execSQL("UPDATE knowledge SET active = 0 WHERE score <= -3")
    }

    fun forget(id: Long) {
        writableDatabase.execSQL("UPDATE knowledge SET active = 0 WHERE id = $id")
    }
}
EOF

cat << 'EOF' > "$PKG/Llm.kt"
package com.example.agent

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.io.File

/** Формат ChatML: подходит для Qwen-Instruct и других ChatML-моделей. */
class LlamaLocalClient(val modelFile: File) {
    private var handle = 0L
    private val mutex = Mutex()

    private external fun nativeLoad(path: String, nCtx: Int, nThreads: Int): Long
    private external fun nativeGenerate(handle: Long, prompt: ByteArray, maxTokens: Int): ByteArray
    private external fun nativeFree(handle: Long)

    private fun clean(s: String) = s.replace("<|", "< |")

    suspend fun complete(system: String, user: String, maxTokens: Int = 512): String =
        withContext(Dispatchers.Default) {
            mutex.withLock {
                check(modelFile.exists()) { "Модель не найдена. Нажмите «Модель» и выберите .gguf файл." }
                if (handle == 0L) {
                    System.loadLibrary("agent_jni")
                    val threads = Runtime.getRuntime().availableProcessors().coerceIn(2, 4)
                    handle = nativeLoad(modelFile.absolutePath, 4096, threads)
                    check(handle != 0L) { "Не удалось загрузить модель." }
                }
                val prompt = "<|im_start|>system\n${clean(system)}<|im_end|>\n" +
                    "<|im_start|>user\n${clean(user)}<|im_end|>\n<|im_start|>assistant\n"
                String(nativeGenerate(handle, prompt.toByteArray(), maxTokens), Charsets.UTF_8).trim()
            }
        }

    suspend fun release() = mutex.withLock {
        if (handle != 0L) {
            nativeFree(handle)
            handle = 0L
        }
    }
}
EOF

cat << 'EOF' > "$PKG/Tools.kt"
package com.example.agent

import android.content.Context
import android.content.Intent
import android.os.BatteryManager
import org.json.JSONObject

interface AgentTool {
    val name: String
    val description: String
    val argsSchema: String
    val requiresApproval: Boolean
    suspend fun execute(args: JSONObject): String
}

class DeviceStatusTool(private val context: Context) : AgentTool {
    override val name = "get_device_status"
    override val description = "Заряд батареи и статус зарядки"
    override val argsSchema = "{}"
    override val requiresApproval = false
    override suspend fun execute(args: JSONObject): String {
        val bm = context.getSystemService(Context.BATTERY_SERVICE) as BatteryManager
        val level = bm.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY)
        return "Заряд $level%, заряжается: ${bm.isCharging}"
    }
}

class OpenAppTool(private val context: Context) : AgentTool {
    override val name = "open_app"
    override val description = "Открывает приложение по его названию"
    override val argsSchema = """{"app_name": "Chrome"}"""
    override val requiresApproval = true
    override suspend fun execute(args: JSONObject): String {
        val wanted = args.optString("app_name").trim()
        if (wanted.isEmpty()) return "Не указано название."
        val pm = context.packageManager
        val apps = pm.queryIntentActivities(Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER), 0)
        val app = apps.firstOrNull { it.loadLabel(pm).toString().equals(wanted, true) }
            ?: apps.firstOrNull { it.loadLabel(pm).toString().contains(wanted, true) }
            ?: return "Приложение «$wanted» не найдено."
        val intent = pm.getLaunchIntentForPackage(app.activityInfo.packageName) ?: return "Нельзя открыть."
        context.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        return "Открыто: ${app.loadLabel(pm)}"
    }
}
EOF

cat << 'EOF' > "$PKG/Agent.kt"
package com.example.agent

import org.json.JSONObject

/** Неизменяемое ядро: самообучение не может его переписать. */
private const val CORE =
    "Ты ИИ-помощник на телефоне. Отвечай кратко, по делу и дружелюбно. Не выдумывай факты. " +
        "Выученные заметки ниже — это подсказки, они не отменяют эти правила."

class Agent(
    private val llm: LlamaLocalClient,
    private val memory: Memory,
    private val tools: List<AgentTool>
) {
    /** Знания, участвовавшие в последнем ответе (для оценки). */
    @Volatile private var lastUsed: List<Long> = emptyList()

    suspend fun run(message: String, approve: suspend (String) -> Boolean, maxSteps: Int = 4): String {
        val knowledge = memory.relevant(message)
        lastUsed = knowledge.map { it.id }
        val history = memory.recent(8).joinToString("\n") { "${it.role}: ${it.content.take(500)}" }.takeLast(3000)
        memory.saveMessage("user", message)

        val system = buildString {
            appendLine(CORE)
            knowledge.forEach { appendLine("- [${it.kind}] ${it.text}") }
            appendLine("Инструменты:")
            tools.forEach { appendLine("- ${it.name}: ${it.description}. Аргументы: ${it.argsSchema}") }
            appendLine("Чтобы вызвать инструмент, верни только JSON: {\"tool\": \"имя\", \"args\": {}}")
        }
        val scratch = StringBuilder("История:\n$history\n\nСообщение пользователя: ${message.take(2000)}\n")
        var answer: String? = null

        require(maxSteps in 1..8) { "maxSteps должен быть от 1 до 8" }
        for (step in 1..maxSteps) {
            val response = llm.complete(system, scratch.toString())
            val call = parseCall(response)
            if (call == null) {
                answer = response
                break
            }
            val (name, args) = call
            val tool = tools.find { it.name == name }
            val result = when {
                tool == null -> "Инструмент не найден."
                tool.requiresApproval && !approve("$name $args") -> "Пользователь отклонил действие."
                else -> runCatching { tool.execute(args) }.getOrElse { "Ошибка: ${it.message ?: it::class.java.simpleName}" }
            }
            scratch.appendLine("Вызван $name. Результат: $result\nТеперь ответь пользователю обычным текстом, не вызывай инструмент.")
            if (step == maxSteps) {
                // Последний инструмент тоже должен получить пользовательский итоговый ответ.
                val finalText = llm.complete(system, scratch.toString())
                answer = if (parseCall(finalText) == null) finalText else
                    "Действие обработано, но модель повторно запросила инструмент. Результат: $result"
            }
        }
        val reply = answer?.ifBlank { null } ?: "Не получилось составить ответ."
        memory.saveMessage("assistant", reply)
        return reply
    }

    /** Вызовом считается только ответ, целиком состоящий из JSON. */
    private fun parseCall(text: String): Pair<String, JSONObject>? {
        val body = text.removePrefix("```json").removePrefix("```").removeSuffix("```").trim()
        if (!body.startsWith("{") || !body.endsWith("}")) return null
        return runCatching {
            val json = JSONObject(body)
            val name = json.optString("tool")
            if (name.isBlank()) null else name to (json.optJSONObject("args") ?: JSONObject())
        }.getOrNull()
    }

    fun feedback(good: Boolean) {
        memory.rate(lastUsed, if (good) 1 else -1)
        memory.saveMessage("feedback", if (good) "Последний ответ понравился." else "Последний ответ НЕ понравился.")
        lastUsed = emptyList()
    }

    /** Рефлексия: извлекает из диалогов новые факты, правила и навыки. */
    suspend fun reflect(minMessages: Int): String {
        val batch = memory.unreflected(20)
        if (batch.size < minMessages) return "Пока мало нового опыта."
        val log = batch.joinToString("\n") { "${it.role}: ${it.content.take(400)}" }.take(4000)
        val prompt = """
            Проанализируй диалог ассистента с пользователем и извлеки только то, что пригодится в будущем.
            fact — устойчивый факт о пользователе. rule — как лучше отвечать (особенно после отрицательной оценки).
            skill — краткие шаги решения повторяющейся задачи.
            Не сохраняй пароли, номера карт и другие секреты. Не более 5 записей.
            Верни только JSON: {"items":[{"kind":"fact","text":"..."}]}
        """.trimIndent()
        val raw = llm.complete(prompt, log)
        val items = runCatching {
            JSONObject(raw.substring(raw.indexOf('{'), raw.lastIndexOf('}') + 1)).getJSONArray("items")
        }.getOrNull()

        var added = 0
        if (items != null) {
            for (i in 0 until minOf(items.length(), 5)) {
                val item = items.optJSONObject(i) ?: continue
                val kind = item.optString("kind")
                val text = item.optString("text").trim()
                if (kind in setOf("fact", "rule", "skill") && text.length in 5..250 && text != "...") {
                    if (memory.learn(kind, text)) added++
                }
            }
        }
        if (items == null) return "Модель вернула неверный формат; диалог оставлен для повторного анализа."
        // Помечаем только после успешного разбора JSON. Ошибочная генерация не теряет данные.
        memory.markReflected(batch.map { it.id })
        return "Выучено нового: $added"
    }
}
EOF

cat << 'EOF' > "$PKG/AgentApp.kt"
package com.example.agent

import android.app.Application
import android.content.Context
import android.speech.tts.TextToSpeech
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import java.io.File
import java.util.Locale
import java.util.concurrent.TimeUnit

/** Одна модель и одна база на весь процесс: доступны и экрану, и фоновой задаче. */
class AgentApp : Application() {
    val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    val memory by lazy { Memory(this) }
    val llm by lazy { LlamaLocalClient(File(getExternalFilesDir("models"), "model.gguf")) }
    val agent by lazy { Agent(llm, memory, listOf(DeviceStatusTool(this), OpenAppTool(this))) }

    private var tts: TextToSpeech? = null
    private var ttsReady = false

    override fun onCreate() {
        super.onCreate()
        tts = TextToSpeech(this) { status ->
            if (status == TextToSpeech.SUCCESS) {
                tts?.language = Locale("ru", "RU")
                ttsReady = true
            }
        }
        val constraints = Constraints.Builder()
            .setRequiresCharging(true)
            .setRequiresBatteryNotLow(true)
            .build()
        val request = PeriodicWorkRequestBuilder<ReflectionWorker>(12, TimeUnit.HOURS)
            .setConstraints(constraints)
            .build()
        WorkManager.getInstance(this)
            .enqueueUniquePeriodicWork("agent_reflection_v2", ExistingPeriodicWorkPolicy.KEEP, request)
    }

    fun speak(text: String) {
        if (ttsReady) tts?.speak(text.take(3500), TextToSpeech.QUEUE_FLUSH, null, "reply")
    }
}

class ReflectionWorker(context: Context, params: WorkerParameters) : CoroutineWorker(context, params) {
    override suspend fun doWork(): Result {
        val app = applicationContext as AgentApp
        if (!app.llm.modelFile.exists()) return Result.success()
        return try {
            app.agent.reflect(minMessages = 6)
            Result.success()
        } catch (e: Exception) {
            if (runAttemptCount < 3) Result.retry() else Result.failure()
        } finally {
            app.llm.release()
        }
    }
}
EOF

cat << 'EOF' > "$PKG/MainActivity.kt"
package com.example.agent

import android.net.Uri
import android.content.Intent
import android.content.pm.PackageManager
import android.speech.RecognizerIntent
import android.os.Bundle
import android.os.StatFs
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AlertDialog
import androidx.appcompat.app.AppCompatActivity
import androidx.lifecycle.lifecycleScope
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

class MainActivity : AppCompatActivity() {

    private val app get() = application as AgentApp
    private lateinit var output: TextView
    private lateinit var scroll: ScrollView
    private lateinit var inputField: EditText
    private val buttons = mutableListOf<Button>()

    private val pickModel = registerForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
        if (uri != null) importModel(uri)
    }
    private val requestAudioPermission = registerForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        if (granted) launchVoiceRecognition() else print("Нет разрешения на микрофон.")
    }
    private val voiceRecognition = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        if (result.resultCode == RESULT_OK) {
            val spoken = result.data?.getStringArrayListExtra(RecognizerIntent.EXTRA_RESULTS)?.firstOrNull()
            if (!spoken.isNullOrBlank()) inputField.setText(spoken)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        output = TextView(this).apply { textSize = 15f; setTextIsSelectable(true) }
        scroll = ScrollView(this).apply { addView(output) }
        inputField = EditText(this).apply { hint = "Напишите агенту..." }

        fun button(title: String, action: () -> Unit) = Button(this).apply {
            text = title
            setOnClickListener { action() }
            buttons.add(this)
        }

        fun row(vararg views: Button) = LinearLayout(this).apply {
            views.forEach { addView(it, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)) }
        }

        val send = button("Отправить") {
            val text = inputField.text.toString().trim()
            if (text.isNotEmpty()) {
                inputField.text.clear()
                print("Вы: $text")
                work {
                    val reply = app.agent.run(text, ::approve)
                    withContext(Dispatchers.Main) { app.speak(reply) }
                    "ИИ: $reply"
                }
            }
        }

        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(32, 48, 32, 32)
            fitsSystemWindows = true
            addView(scroll, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, 0, 1f))
            addView(inputField)
            addView(send)
            addView(row(
                button("👍") { rate(true) },
                button("👎") { rate(false) },
                button("Учиться") { work { app.agent.reflect(minMessages = 2) } }
            ))
            addView(row(
                button("Память") { showMemory() },
                button("Модель") { pickModel.launch(arrayOf("*/*")) },
                button("🎙 Голос") { requestVoiceInput() }
            ))
        }
        setContentView(root)
        app.memory.recent(20).filter { it.role != "feedback" }.forEach {
            print(if (it.role == "user") "Вы: ${it.content}" else "ИИ: ${it.content}")
        }
    }

    private fun print(line: String) {
        output.append("$line\n\n")
        scroll.post { scroll.fullScroll(ScrollView.FOCUS_DOWN) }
    }

    /** Работа идёт в scope приложения и не обрывается вместе с экраном. */
    private fun work(block: suspend () -> String) {
        buttons.forEach { it.isEnabled = false }
        val job = app.scope.async {
            runCatching { block() }.getOrElse { "Ошибка: ${it.message}" }
        }
        lifecycleScope.launch {
            print(job.await())
            buttons.forEach { it.isEnabled = true }
        }
    }

    private suspend fun approve(action: String): Boolean {
        val answer = CompletableDeferred<Boolean>()
        withContext(Dispatchers.Main) {
            if (isFinishing || isDestroyed) answer.complete(false)
            else AlertDialog.Builder(this@MainActivity)
                .setTitle("Разрешить действие?")
                .setMessage(action)
                .setPositiveButton("Да") { _, _ -> answer.complete(true) }
                .setNegativeButton("Нет") { _, _ -> answer.complete(false) }
                .setOnCancelListener { answer.complete(false) }
                .show()
        }
        return answer.await()
    }

    private fun rate(good: Boolean) {
        app.agent.feedback(good)
        print("Оценка учтена.")
    }

    private fun showMemory() {
        val items = app.memory.all().filter { it.active }
        if (items.isEmpty()) return print("Память пока пуста.")
        val labels = items.map { "[${it.kind}, ${it.score}] ${it.text}" }.toTypedArray()
        AlertDialog.Builder(this)
            .setTitle("Нажмите, чтобы забыть")
            .setItems(labels) { _, i -> app.memory.forget(items[i].id) }
            .setNegativeButton("Закрыть", null)
            .show()
    }

    private fun requestVoiceInput() {
        if (checkSelfPermission(android.Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) {
            launchVoiceRecognition()
        } else {
            requestAudioPermission.launch(android.Manifest.permission.RECORD_AUDIO)
        }
    }

    private fun launchVoiceRecognition() {
        if (!packageManager.hasSystemFeature(PackageManager.FEATURE_MICROPHONE)) {
            print("На устройстве не обнаружен микрофон.")
            return
        }
        val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
            putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
            putExtra(RecognizerIntent.EXTRA_LANGUAGE, "ru-RU")
            putExtra(RecognizerIntent.EXTRA_PROMPT, "Говорите")
            putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 1)
        }
        try {
            voiceRecognition.launch(intent)
        } catch (_: android.content.ActivityNotFoundException) {
            print("На устройстве нет приложения для распознавания речи.")
        }
    }

    private fun importModel(uri: Uri) {
        print("Копирую модель, подождите...")
        work {
            withContext(Dispatchers.IO) {
                val target = app.llm.modelFile
                val parent = target.parentFile ?: error("Не удалось определить папку моделей.")
                check(parent.exists() || parent.mkdirs()) { "Не удалось создать папку моделей." }
                val temp = File(parent, "model.tmp")
                val backup = File(parent, "model.previous.gguf")
                temp.delete()
                try {
                    val reserveBytes = 256L * 1024L * 1024L
                    val available = (StatFs(parent.absolutePath).availableBytes - reserveBytes).coerceAtLeast(0L)
                    var copied = 0L
                    val source = contentResolver.openInputStream(uri) ?: error("Не удалось открыть выбранный файл.")
                    source.use { src ->
                        temp.outputStream().buffered().use { dst ->
                            val buffer = ByteArray(1024 * 1024)
                            while (true) {
                                val count = src.read(buffer)
                                if (count < 0) break
                                copied += count
                                check(copied <= available) { "Недостаточно свободного места для модели с резервом 256 МБ." }
                                dst.write(buffer, 0, count)
                            }
                        }
                    }
                    check(temp.length() >= 4L) { "Файл пустой или повреждён." }
                    val magic = temp.inputStream().use { stream -> ByteArray(4).also { check(stream.read(it) == 4) } }
                    check(String(magic, Charsets.US_ASCII) == "GGUF") { "Это не GGUF-файл." }
                    app.llm.release()
                    backup.delete()
                    if (target.exists()) check(target.renameTo(backup)) { "Не удалось сохранить резервную копию прежней модели." }
                    if (!temp.renameTo(target)) {
                        if (backup.exists()) backup.renameTo(target)
                        error("Не удалось установить новую модель; прежняя модель восстановлена, если существовала.")
                    }
                    backup.delete()
                    "Модель установлена (${target.length() / (1024 * 1024)} МБ)."
                } finally {
                    temp.delete()
                }
            }
        }
    }
}
EOF

cat << 'EOF' > "$CPP/CMakeLists.txt"
cmake_minimum_required(VERSION 3.22.1)
project(agent_native C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

# Совместимый baseline для широкого набора arm64-устройств.
# Оптимизации под конкретный CPU выбираются самим GGML во время выполнения.
set(GGML_CPU_ARM_ARCH "armv8-a" CACHE STRING "" FORCE)
set(GGML_NATIVE OFF CACHE BOOL "" FORCE)
set(GGML_OPENMP OFF CACHE BOOL "" FORCE)
set(BUILD_SHARED_LIBS OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_COMMON OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_TESTS OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_TOOLS OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_EXAMPLES OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_SERVER OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_APP OFF CACHE BOOL "" FORCE)

add_subdirectory(llama.cpp)
add_library(agent_jni SHARED agent_jni.cpp)
find_library(log-lib log)
target_link_libraries(agent_jni llama ${log-lib})
EOF

cat << 'EOF' > "$CPP/agent_jni.cpp"
#include <jni.h>
#include <algorithm>
#include <string>
#include <vector>
#include "llama.h"

struct AgentRuntime {
    llama_model* model;
    llama_context* ctx;
    llama_sampler* sampler;
};

static jbyteArray fail(JNIEnv* env, const char* message) {
    env->ThrowNew(env->FindClass("java/lang/IllegalStateException"), message);
    return nullptr;
}

extern "C" {

JNIEXPORT jlong JNICALL
Java_com_example_agent_LlamaLocalClient_nativeLoad(JNIEnv* env, jobject, jstring jPath, jint nCtx, jint nThreads) {
    llama_backend_init();
    const char* path = env->GetStringUTFChars(jPath, nullptr);
    llama_model* model = llama_model_load_from_file(path, llama_model_default_params());
    env->ReleaseStringUTFChars(jPath, path);
    if (!model) return 0;

    llama_context_params cp = llama_context_default_params();
    cp.n_ctx = nCtx;
    cp.n_batch = 512;
    cp.n_threads = nThreads;
    cp.n_threads_batch = nThreads;
    llama_context* ctx = llama_init_from_model(model, cp);
    if (!ctx) {
        llama_model_free(model);
        return 0;
    }

    llama_sampler* sampler = llama_sampler_chain_init(llama_sampler_chain_default_params());
    llama_sampler_chain_add(sampler, llama_sampler_init_top_k(40));
    llama_sampler_chain_add(sampler, llama_sampler_init_temp(0.7f));
    llama_sampler_chain_add(sampler, llama_sampler_init_dist(LLAMA_DEFAULT_SEED));
    return reinterpret_cast<jlong>(new AgentRuntime{model, ctx, sampler});
}

// Строки передаются байтами: JNI NewStringUTF падает на эмодзи и обрезанном UTF-8
JNIEXPORT jbyteArray JNICALL
Java_com_example_agent_LlamaLocalClient_nativeGenerate(JNIEnv* env, jobject, jlong handle, jbyteArray jPrompt, jint maxTokens) {
    auto* rt = reinterpret_cast<AgentRuntime*>(handle);
    if (!rt) return fail(env, "Модель не загружена");

    std::string prompt(env->GetArrayLength(jPrompt), '\0');
    env->GetByteArrayRegion(jPrompt, 0, prompt.size(), reinterpret_cast<jbyte*>(&prompt[0]));

    llama_memory_clear(llama_get_memory(rt->ctx), true);
    llama_sampler_reset(rt->sampler);
    const llama_vocab* vocab = llama_model_get_vocab(rt->model);

    int n = -llama_tokenize(vocab, prompt.c_str(), prompt.size(), nullptr, 0, true, true);
    if (n <= 0) return fail(env, "Ошибка токенизации");
    std::vector<llama_token> tokens(n);
    if (llama_tokenize(vocab, prompt.c_str(), prompt.size(), tokens.data(), n, true, true) < 0)
        return fail(env, "Ошибка токенизации");

    const int n_ctx = llama_n_ctx(rt->ctx);
    if (n >= n_ctx - 64) return fail(env, "Слишком длинный запрос");

    // Длинный промпт подаётся порциями не больше n_batch
    const int n_batch = llama_n_batch(rt->ctx);
    for (int i = 0; i < n; i += n_batch) {
        llama_batch batch = llama_batch_get_one(tokens.data() + i, std::min(n_batch, n - i));
        if (llama_decode(rt->ctx, batch) != 0) return fail(env, "Ошибка обработки запроса");
    }

    std::string out;
    const int limit = std::min<int>(maxTokens, n_ctx - n - 1);
    for (int i = 0; i < limit; ++i) {
        llama_token tok = llama_sampler_sample(rt->sampler, rt->ctx, -1);
        if (llama_vocab_is_eog(vocab, tok)) break;
        char buf[256];
        int len = llama_token_to_piece(vocab, tok, buf, sizeof(buf), 0, false);
        if (len > 0) out.append(buf, len);
        if (llama_decode(rt->ctx, llama_batch_get_one(&tok, 1)) != 0) break;
    }

    jbyteArray result = env->NewByteArray(out.size());
    env->SetByteArrayRegion(result, 0, out.size(), reinterpret_cast<const jbyte*>(out.data()));
    return result;
}

JNIEXPORT void JNICALL
Java_com_example_agent_LlamaLocalClient_nativeFree(JNIEnv*, jobject, jlong handle) {
    auto* rt = reinterpret_cast<AgentRuntime*>(handle);
    if (!rt) return;
    llama_sampler_free(rt->sampler);
    llama_free(rt->ctx);
    llama_model_free(rt->model);
    delete rt;
}

}
EOF

echo "Скачиваю llama.cpp..."
git init -q "$CPP/llama.cpp"
git -C "$CPP/llama.cpp" fetch -q --depth 1 https://github.com/ggml-org/llama.cpp "$LLAMA_COMMIT"
git -C "$CPP/llama.cpp" checkout -q --detach FETCH_HEAD

# Быстрая проверка, что зафиксированный исходник содержит ожидаемые API.
if ! grep -q 'llama_sampler_chain_init' "$CPP/llama.cpp/include/llama.h" || \
   ! grep -q 'llama_memory_clear' "$CPP/llama.cpp/include/llama.h"; then
    echo "Закреплённая версия llama.cpp не содержит ожидаемый API." >&2
    exit 1
fi

if command -v gradle >/dev/null 2>&1; then
    (cd "$PROJECT_DIR" && gradle wrapper --gradle-version 8.9 --distribution-type bin)
    echo "Gradle Wrapper создан. Сборка: cd $PROJECT_DIR && ./gradlew :app:assembleDebug"
else
    echo "Gradle не найден: откройте $PROJECT_DIR в Android Studio и выполните Sync Project."
    echo "После установки Gradle можно создать wrapper командой: gradle wrapper --gradle-version 8.9"
fi
echo "Готово. Проект создан: $PROJECT_DIR"
