extends Node
## Клиент OpenRouter. Модель: google/gemma-4-26b-a4b-it (быстрая, ~1 с на ответ). Подключён как автозагрузка "LLM".
##
## Ключ ищется так:
##   1) переменная окружения OPENROUTER_API_KEY;
##   2) файл user://secrets.cfg, секция [openrouter], ключ api_key.
## Не кладите ключ в res:// — он попадёт в собранную игру и в git.
##
## Запасной вариант: "google/gemini-2.5-flash-lite" (так же быстро, в 2 раза дороже).
## Модели с обязательным рассуждением (например liquid/lfm-3-1.7b) отвечают
## 20-80 секунд; для них поднимите max_tokens до 2500 и timeout до 150.

const API_URL := "https://openrouter.ai/api/v1/chat/completions"
const MODEL := "google/gemma-4-26b-a4b-it"
const RETRY_CODES := [429, 500, 502, 503, 504]

var api_key := ""
var voice_key := ""  # бесплатный ключ Groq для распознавания речи (gsk_...)

const STT_URL := "https://api.groq.com/openai/v1/audio/transcriptions"
const STT_MODEL := "whisper-large-v3-turbo"


func _ready() -> void:
	api_key = OS.get_environment("OPENROUTER_API_KEY")
	if api_key.is_empty():
		var cfg := ConfigFile.new()
		if cfg.load("user://secrets.cfg") == OK:
			api_key = str(cfg.get_value("openrouter", "api_key", ""))
	if api_key.is_empty():
		api_key = _embedded_key()
	voice_key = OS.get_environment("GROQ_API_KEY")
	if voice_key.is_empty():
		var vc := ConfigFile.new()
		if vc.load("user://secrets.cfg") == OK:
			voice_key = str(vc.get_value("groq", "api_key", ""))
	if api_key.is_empty():
		push_warning("OpenRouter: ключ не найден (OPENROUTER_API_KEY или user://secrets.cfg)")


## Ключ, вшитый при сборке APK (файл scripts/embedded_key.gd не хранится в git).
## Он лишь слегка спрятан (XOR), из APK его всё равно можно достать,
## поэтому для сборки нужен отдельный ключ с лимитом трат.
func _embedded_key() -> String:
	var path := "res://scripts/embedded_key.gd"
	if not ResourceLoader.exists(path):
		return ""
	var k = load(path)
	var data: Array = k.DATA
	var mask: Array = k.MASK
	var out := PackedByteArray()
	for i in data.size():
		out.append(int(data[i]) ^ int(mask[i % mask.size()]))
	return out.get_string_from_utf8()


## Сохраняет ключ, введённый в игре, в user://secrets.cfg (на телефоне это личная папка приложения).
func save_key(key: String) -> Error:
	var cfg := ConfigFile.new()
	var err := cfg.load("user://secrets.cfg")
	if err != OK and err != ERR_FILE_NOT_FOUND:
		return err
	cfg.set_value("openrouter", "api_key", key)
	err = cfg.save("user://secrets.cfg")
	if err == OK:
		api_key = key
	return err


func check_key(key: String) -> Dictionary:
	return await _request_chat(key, [{"role": "user", "content": "Ответь одним словом: привет."}], 0.0, 64, 0, MODEL, 20.0)


## Отправляет сообщения и возвращает {"ok": bool, "text": String, "error": String}.
## Использование: var res = await LLM.chat([{"role": "user", "content": "Привет"}])
func chat(messages: Array, temperature := 0.8, max_tokens := 400, retries := 3, model := MODEL) -> Dictionary:
	return await _request_chat(api_key, messages, temperature, max_tokens, retries, model, 45.0)


func _request_chat(key: String, messages: Array, temperature: float, max_tokens: int, retries: int, model: String, timeout: float) -> Dictionary:
	if key.is_empty():
		return {"ok": false, "text": "", "error": "Нет API-ключа OpenRouter"}

	var body := JSON.stringify({
		"model": model,
		"messages": messages,
		"temperature": temperature,
		"max_tokens": max_tokens,
	})
	var headers := PackedStringArray([
		"Authorization: Bearer " + key,
		"Content-Type: application/json",
	])

	for attempt in range(retries + 1):
		var http := HTTPRequest.new()
		http.timeout = timeout
		add_child(http)
		var err := http.request(API_URL, headers, HTTPClient.METHOD_POST, body)
		if err != OK:
			http.queue_free()
			return {"ok": false, "text": "", "error": "Не удалось отправить запрос (%d)" % err}

		# result, response_code, headers, body
		var r: Array = await http.request_completed
		http.queue_free()
		var code: int = r[1]
		var raw_body := (r[3] as PackedByteArray).get_string_from_utf8()
		var data = null if raw_body.is_empty() else JSON.parse_string(raw_body)

		if r[0] == HTTPRequest.RESULT_SUCCESS and code == 200 and data is Dictionary and not data.has("error"):
			var text := ""
			var choices = data.get("choices")
			if choices is Array and not choices.is_empty() and choices[0] is Dictionary:
				var message = choices[0].get("message")
				if message is Dictionary and message.get("content") is String:
					text = message["content"]
			if text.strip_edges().is_empty():
				if attempt < retries:
					continue
				return {"ok": false, "text": "", "error": "Gemma вернула пустой ответ"}
			return {"ok": true, "text": text, "error": ""}

		var retryable: bool = r[0] != HTTPRequest.RESULT_SUCCESS or code in RETRY_CODES
		if retryable and attempt < retries:
			await get_tree().create_timer(pow(2.0, attempt)).timeout
			continue

		var msg := "HTTP %d" % code if code != 0 else "нет сети (код %d)" % r[0]
		match code:
			401: msg += " — OpenRouter отклонил API-ключ"
			402: msg += " — проверь баланс OpenRouter и лимит расходов ключа"
			429: msg += " — превышен лимит запросов, попробуй позже"
			0:
				if r[0] == HTTPRequest.RESULT_TIMEOUT:
					msg = "OpenRouter не ответил вовремя. Попробуй ещё раз"
			_:
				if data is Dictionary and data.get("error") is Dictionary:
					var detail := str(data["error"].get("message", "")).replace(key, "[скрыто]")
					msg += " — " + detail.left(220)
		return {"ok": false, "text": "", "error": msg}

	return {"ok": false, "text": "", "error": "Не удалось получить ответ"}


func save_voice_key(key: String) -> void:
	voice_key = key.strip_edges()
	var cfg := ConfigFile.new()
	cfg.load("user://secrets.cfg")
	cfg.set_value("groq", "api_key", voice_key)
	cfg.save("user://secrets.cfg")


## Распознаёт речь бесплатным Whisper от Groq. Принимает WAV, возвращает {"ok", "text", "error"}.
func transcribe(wav: PackedByteArray) -> Dictionary:
	if voice_key.is_empty():
		return {"ok": false, "text": "", "error": "нет ключа для голоса"}
	var boundary := "----kontora%d" % randi()
	var body := PackedByteArray()
	for kv in [["model", STT_MODEL], ["language", "ru"], ["response_format", "json"]]:
		body.append_array(("--%s\r\nContent-Disposition: form-data; name=\"%s\"\r\n\r\n%s\r\n" % [boundary, kv[0], kv[1]]).to_utf8_buffer())
	body.append_array(("--%s\r\nContent-Disposition: form-data; name=\"file\"; filename=\"voice.wav\"\r\nContent-Type: audio/wav\r\n\r\n" % boundary).to_utf8_buffer())
	body.append_array(wav)
	body.append_array(("\r\n--%s--\r\n" % boundary).to_utf8_buffer())
	var headers := PackedStringArray([
		"Authorization: Bearer " + voice_key,
		"Content-Type: multipart/form-data; boundary=" + boundary,
	])
	var http := HTTPRequest.new()
	http.timeout = 30.0
	add_child(http)
	var err := http.request_raw(STT_URL, headers, HTTPClient.METHOD_POST, body)
	if err != OK:
		http.queue_free()
		return {"ok": false, "text": "", "error": "не удалось отправить (%d)" % err}
	var r: Array = await http.request_completed
	http.queue_free()
	var code: int = r[1]
	var data = JSON.parse_string((r[3] as PackedByteArray).get_string_from_utf8())
	if r[0] == HTTPRequest.RESULT_SUCCESS and code == 200 and data is Dictionary:
		return {"ok": true, "text": str(data.get("text", "")).strip_edges(), "error": ""}
	var msg := "HTTP %d" % code if code != 0 else "нет сети"
	if code == 401:
		msg = "ключ голоса не подходит"
	elif data is Dictionary and data.get("error") is Dictionary:
		msg += ": " + str(data["error"].get("message", ""))
	return {"ok": false, "text": "", "error": msg}
