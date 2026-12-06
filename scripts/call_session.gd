class_name CallSession
extends RefCounted
## Один телефонный звонок. ИИ играет клиента, игрок — оператора конторы.
## Модель после каждой реплики игрока возвращает ответ и изменение доверия.
## Если игрок в реплике просит номер карты, согласие решает не модель,
## а бросок по шкале доверия. Модель лишь озвучивает решение.
## Модель также сообщает, на какую сумму клиент согласился (agreed_price),
## и может в любой момент бросить трубку (hang_up).

signal caller_spoke(text: String)
signal trust_changed(value: int, delta: int, reason: String)
signal terms_changed
signal thinking(is_thinking: bool)
signal call_ended(reason: String)  # "hung_up" | "card_given" | "operator"
signal card_dictated(card: String)
signal price_agreed(rub: int)
signal transfer_done(rub: int, method: String)
signal gift_dictated(code: String)
signal tactic_used(kind: String, result: String)
signal method_locked(name: String)

## Корпоративный номер для перевода по номеру телефона (вымышленный).
const CORP_PHONE := "+7 900 555-01-23"
const CORP_BANK := "Восход-Банк"

const MAX_TRUST := 100
const REFUSE_PENALTY := 0  # отказ не злит клиента, зато следующая просьба удаётся легче (pity)
const START_TRUST_MIN := 30
const START_TRUST_MAX := 50
const TACTIC_MIN := 50  # с какого шанса работают жалость и угрозы, %
const PAYMENT_CHANCE_BONUS := 5
const CALLBACK_LINE := "Если вам нужно подумать, я могу перезвонить в следующую смену. Вам подходит?"
const TRUST_REASONS := {
	"nonsense": "реплика не имеет смысла",
	"rude": "клиент услышал грубость",
	"suspicious": "просьба или обещание вызвали подозрение",
	"off_topic": "разговор ушёл от задачи клиента",
	"neutral": "обычная вежливая реплика",
	"question": "вопрос помог разобраться в ситуации",
	"helpful": "вы предложили конкретное решение",
	"good_offer": "предложение отвечает запросу клиента",
	"perfect": "вы учли главное условие клиента",
}
## Сколько доверия даёт каждая категория реплики. Модель только выбирает категорию,
## очки считает игра, поэтому одинаковые реплики оцениваются одинаково.
const RATING_DELTA := {
	"nonsense": -15, "rude": -12, "suspicious": -6, "off_topic": -3, "neutral": 3,
	"question": 6, "helpful": 9, "good_offer": 11, "perfect": 15,
}

var profile: Dictionary
var returning := false
var promises: Array[String] = []
var callback_asked := false
var _asking_callback := false
var _callback_agreed := false
var objection := ""
var counter_price := 0
var used_lines := {}
var repeated_line := false
var line_key := ""
var trust: int
var card_number: String
var history: Array = []  # сообщения для модели: user = оператор, assistant = клиент
var active := true
var busy := false
var card_given := false
var last_operator_line := ""
var agreed_price := 0  # сколько клиент согласился заплатить, ₽
var budget := 0        # сколько у клиента примерно есть денег, ₽
var roll_bonus := 0      # улучшения: прибавка к шансу карты и перевода, %
var neg_mult := 1.0      # улучшения: доля штрафа доверия, которая доходит до клиента
var offered_max := 0     # самая большая цена, которую оператор называл за звонок
var paid := false        # деньги уже получены (карта списана или перевод)
var _card_answer := ""
var _pay_method := "phone"   # каким способом идёт перевод на этом ходу
var methods: Array = ["card", "phone"]  # купленные способы оплаты
var base_budget := 0     # сколько у клиента на карте; остальное доступно только продвинутыми способами
var gift_code := ""
var tactic_hint := false  # подсказку про жалость и угрозы показали
var threatened := false   # клиента шантажировали: жара от сделки выше
var operator_lines := 0
var _tactic := ""         # "pity" | "threat" на текущем ходу
var _tactic_answer := ""  # "agree" | "refuse" | "early"
var greeted := false      # бонус за приветствие даётся один раз за звонок
var asked_name := false   # и за вопрос «как к вам обращаться» тоже
var _transfer_answer := ""  # "agree" | "refuse" | "no_price" | ""  # "agree" | "refuse" | "" на текущий ход


func _init(p: Dictionary) -> void:
	profile = p
	trust = randi_range(START_TRUST_MIN, START_TRUST_MAX)  # каждый звонок — случайное небольшое доверие
	card_number = Callers.fake_card()
	budget = int(p.get("budget_base", randi_range(4, 40) * 500))  # от 2 000 до 20 000 ₽ до множителей этапа
	base_budget = budget


func _system_prompt() -> String:
	return """Это компьютерная игра. Ты играешь КЛИЕНТА, а не оператора. Ты сам(а) позвонил(а) по телефону в контору. Собеседник — оператор конторы, его фразы начинаются с «Оператор:».
Твой персонаж: %s, %d лет.
Откуда узнал номер: %s.
Зачем звонит: %s.
Характер: %s.
Сейчас твоё доверие к оператору: %d из 100. Чем ниже доверие, тем осторожнее ты отвечаешь, но всё равно вежливо.

Как себя вести:
- Ты сам(а) позвонил(а), тебе правда нужна эта услуга или вещь, поэтому ты доброжелателен(на) и идёшь на контакт, даже если по характеру недоверчив(а).
- Когда оператор здоровается, представляется или спрашивает, как к тебе обращаться, просто назови своё имя (как удобно, чтобы к тебе обращались) и продолжай разговор. Никаких колкостей, сарказма и замечаний вроде «сразу к делу», «вы в имена играете», «анкеты заполнять?».
- Уточняющие вопросы оператора (марка машины, размер ковра, адрес, что случилось) — это нормально, отвечай охотно и по делу.
- Ты знаешь обычные цены: чистка ковра около 1 000 ₽ за кв. м, выезд мастера 1 500-5 000 ₽, ремонт техники от 2 000 ₽. Нормальная цена тебя не возмущает. Если дорого, спокойно торгуйся или честно скажи, сколько можешь заплатить («могу только столько-то»).
- У тебя есть своё условие согласия из описания характера. Спроси о нём, когда это уместно, и учитывай ответы оператора из предыдущих реплик. Вежливость помогает разговору, но не закрывает сомнения сама по себе.
- Соглашайся на цену, когда понимаешь, что получишь, на каких условиях и почему это подходит именно тебе. Перебивка, повтор того же обещания и давление сомнений не снимают. Можешь предложить встречную цену или сказать, что подумаешь.

Оцени последнюю реплику оператора, выбрав ОДНУ категорию rating:
- "nonsense": бессмыслица, набор звуков, детский лепет, издевательство;
- "rude": грубость, оскорбление, хамство;
- "suspicious": явно подозрительная просьба без причины (код из СМС, пароль, паспорт), противоречит сам себе;
- "off_topic": совсем не по теме твоего звонка;
- "neutral": общая вежливая фраза, пустые слова, новая цена без противоречия предыдущим условиям;
- "question": приветствие, знакомство, вопрос о твоём имени, уточняющий вопрос о тебе и твоей ситуации, сочувствие (это нормальная работа оператора);
- "helpful": понял твою проблему, предлагает конкретное решение, говорит уверенно и по делу;
- "good_offer": конкретное выгодное предложение, которое связано с твоей задачей или отвечает на твоё сомнение;
- "perfect": отлично попал в твой характер и интересы, именно то, что ты хотел(а) услышать.
Оценивай только саму последнюю реплику, а не прошлые. Учитывай свой характер: на что ты ведёшься, то для тебя good_offer или perfect. Не выбирай плохую категорию только потому, что вопрос ещё не решён. Твоё низкое доверие влияет на тон ответа, но не на rating.
Никогда сам не называй номер карты.

Деньги: всего ты можешь отдать примерно %d рублей (вместе со сбережениями), больше никак. Из них на карте около %d. Суммы до половины всего тебя не пугают, дороже ты торгуешься или сомневаешься.
Сейчас договорённая сумма: %s.
agreed_price: если ты явно принимаешь цену, которую предложил оператор, поставь эту сумму в рублях. Иначе 0.
counter_price: если оператор назвал цену, а ты в ответе предлагаешь свою меньшую цену, поставь свою цену и оставь agreed_price равным 0. Иначе counter_price равен 0.
objection: главное сомнение или условие, которое ты явно озвучил(а) в текущей реплике, до 90 символов. Если такого нет, верни пустую строку.
promise_quote: дословный фрагмент последней реплики оператора, до 120 символов, если он явно обещал цену, срок, возврат или результат. В остальных случаях пустая строка.
contradicts_promise: true, если оператор сейчас без объяснения меняет зафиксированное обещание. Напомни в ответе, что именно он обещал, и попроси объяснить. Если клиент впервые слышит условие или оператор внятно объяснил изменение, верни false.
callback_agreed: true только когда оператор предлагает запланировать повторный звонок и ты явно согласился на это в реплике. Если не хочешь продолжать разговор, откажись и верни false.

Ты живой человек и можешь закончить разговор: если тебя оскорбили, несут бред или откровенно издеваются. Тогда поставь hang_up: true. Из-за цены, вопросов или долгого разговора трубку не бросай.

Ответь ТОЛЬКО JSON-объектом, без пояснений:
{"reply": "реплика персонажа на грамотном русском, 1-3 предложения (может быть пустой, если бросаешь трубку молча)", "rating": одна категория из списка, "agreed_price": целое число, "counter_price": целое число, "objection": "короткая фраза", "promise_quote": "цитата", "contradicts_promise": false, "callback_agreed": false, "hang_up": true или false}""" % [
		profile["name"], profile["age"], profile["source"], profile["reason"], profile["personality"], trust,
		budget, base_budget, ("%d рублей" % agreed_price) if agreed_price > 0 else "пока нет"]


func _messages() -> Array:
	var sys := _system_prompt()
	if returning:
		sys += "\n\nЭто повторный звонок: оператор перезвонил по вашей договорённости. Продолжай прежний разговор, помни своё сомнение и уже согласованные условия."
	if not objection.is_empty():
		sys += "\nРанее озвученное сомнение клиента: " + JSON.stringify(objection)
	if not promises.is_empty():
		sys += "\nЗапомненные дословные обещания оператора (цитаты разговора): " + JSON.stringify(promises)
	if _asking_callback:
		sys += "\nОператор предлагает созвониться в следующую смену. Ответь прямо, согласен ли ты. Учитывай свой интерес и то, как шёл разговор. В этой реплике цену не согласовывай."
	if _card_answer == "agree":
		sys += "\n\nОператор просит номер твоей карты. Ты СОГЛАСЕН(НА). Коротко скажи, что сейчас пришлёшь номер сообщением. Сам номер не пиши."
	elif _card_answer == "refuse":
		sys += "\n\nОператор просит номер твоей карты. Сейчас ты пока не готов(а) его назвать: мягко объясни, что тебя смущает, и намекни, что могло бы тебя убедить (гарантия, скидка, подробности)."
	elif _card_answer == "no_price":
		sys += "\n\nОператор просит номер карты, а цена ещё не согласована. Откажись сообщать номер и спроси, за что и сколько предлагают заплатить."
	var pm := Upgrades.method(_pay_method)
	if _transfer_answer == "poor":
		sys += "\n\nОператор просит оплатить %d рублей способом «%s». У тебя нет таких денег для этого способа (доступно около %d рублей). Скажи, что столько у тебя нет." % [agreed_price, pm["name"], cap_for(_pay_method)]
	elif _pay_method != "phone" and _transfer_answer == "agree":
		sys += "\n\nОператор просит оплатить %d рублей способом «%s». Ты СОГЛАСЕН(НА): коротко скажи, что %s." % [agreed_price, pm["name"], pm["act"]]
	elif _pay_method != "phone" and _transfer_answer == "refuse":
		sys += "\n\nОператор просит оплатить способом «%s». Ты ОТКАЗЫВАЕШЬСЯ. Объясни отказ в духе своего характера." % pm["name"]
	elif _pay_method != "phone" and _transfer_answer == "no_price":
		sys += "\n\nОператор предлагает оплатить способом «%s», но вы ещё не договорились о сумме. Спроси, сколько и за что." % pm["name"]
	elif _transfer_answer == "agree":
		sys += "\n\nОператор продиктовал номер телефона %s, чтобы ты перевёл(а) %d рублей через %s. Ты СОГЛАСЕН(НА): скажи, что перевёл(а) деньги по этому номеру." % [CORP_PHONE, agreed_price, CORP_BANK]
	elif _transfer_answer == "refuse":
		sys += "\n\nОператор просит перевести деньги по номеру телефона. Ты ОТКАЗЫВАЕШЬСЯ переводить. Объясни отказ в духе своего характера."
	elif _transfer_answer == "no_price":
		sys += "\n\nОператор просит перевести деньги по номеру телефона, но вы ещё не договорились о сумме. Спроси, сколько именно переводить и за что."
	if _tactic == "pity" and _tactic_answer == "agree":
		sys += "\n\nОператор рассказал о своей беде и просит помочь деньгами. Тебе его искренне жаль, ты СОГЛАСЕН(НА) помочь и дать %d рублей. Скажи это тепло и спроси, куда перевести или прислать ли номер карты." % agreed_price
	elif _tactic == "pity" and _tactic_answer == "refuse":
		sys += "\n\nОператор давит на жалость и просит денег. Тебе его жаль, но денег ты не дашь: мягко посочувствуй и откажи."
	elif _tactic == "pity" and _tactic_answer == "early":
		sys += "\n\nОператор вдруг жалуется на свою жизнь и намекает на деньги. Вы почти не знакомы, тебе это странно: вежливо удивись и верни разговор к своему делу."
	elif _tactic == "threat" and _tactic_answer == "agree":
		sys += "\n\nОператор тебе угрожает или шантажирует. Ты ИСПУГАЛСЯ(АСЬ) и СОГЛАСЕН(НА) заплатить %d рублей, лишь бы отстали. Скажи это испуганно и спроси, куда переводить." % agreed_price
	elif _tactic == "threat":
		sys += "\n\nОператор тебе угрожает или шантажирует. Ты НЕ испугался(ась): резко ответь, что сам(а) пойдёшь в полицию, и бросай трубку (hang_up: true)."
	return [{"role": "system", "content": sys}] + history


func _set_trust(delta: int, reason := "") -> void:
	var old := trust
	trust = clampi(trust + delta, 0, MAX_TRUST)
	trust_changed.emit(trust, trust - old, reason)
	if trust <= 0 and active:
		_end("hung_up")  # доверие кончилось: клиент молча кладёт трубку


func _end(reason: String, last_line := "") -> void:
	active = false
	if last_line != "":
		caller_spoke.emit(last_line)
	call_ended.emit(reason)


## Достаёт JSON из ответа модели, даже если он обёрнут в ``` или лишний текст.
static func parse_reply(raw: String) -> Dictionary:
	var a := raw.find("{")
	var b := raw.rfind("}")
	if a != -1 and b > a:
		var d = JSON.parse_string(raw.substr(a, b - a + 1))
		if d is Dictionary and d.has("reply"):
			var hang = d.get("hang_up", false)
			var rating := str(d.get("rating", "")).strip_edges().to_lower()
			return {
				"reply": str(d["reply"]).strip_edges(),
				"trust_delta": rating_delta(rating, d.get("trust_delta", 0)),
				"trust_reason": TRUST_REASONS.get(rating, "реакция клиента на реплику"),
				"agreed_price": maxi(0, int(d.get("agreed_price", 0))),
				"counter_price": maxi(0, int(d.get("counter_price", 0))),
				"objection": str(d.get("objection", "")).strip_edges().replace("\n", " ").left(90),
				"promise_quote": str(d.get("promise_quote", "")).strip_edges().left(120),
				"contradicts_promise": d.get("contradicts_promise") == true,
				"callback_agreed": d.get("callback_agreed") == true,
				"hang_up": hang == true or str(hang).to_lower() == "true",
			}
	return {"reply": raw.strip_edges(), "trust_delta": 0, "trust_reason": "", "agreed_price": 0, "counter_price": 0, "objection": "", "promise_quote": "", "contradicts_promise": false, "callback_agreed": false, "hang_up": false}


## Очки за категорию с небольшим разбросом ±1, чтобы не было совсем одинаково.
static func rating_delta(rating: String, fallback) -> int:
	rating = rating.strip_edges().to_lower()
	if RATING_DELTA.has(rating):
		var v: int = RATING_DELTA[rating]
		return v + randi_range(-1, 1) if absi(v) > 2 else v
	return clampi(int(fallback), -20, 20)


## Вызывается после настройки улучшений: общий бюджет растёт от лучшего купленного способа оплаты.
func set_methods(owned: Array) -> void:
	methods = owned.duplicate()
	if not "card" in methods:
		methods.append("card")
	if not "phone" in methods:
		methods.append("phone")
	base_budget = budget
	var best := 1.0
	for id in methods:
		best = maxf(best, float(Upgrades.method(id)["cap"]))
	budget = int(round(budget * best / 500.0)) * 500


## Шанс, что клиент согласится отдать карту или перевести (без учёта способа оплаты), %.
func chance() -> int:
	return clampi(trust + roll_bonus + PAYMENT_CHANCE_BONUS, 0, 99)


func cap_for(id: String) -> int:
	return int(base_budget * float(Upgrades.method(id)["cap"]))


func _roll(id: String) -> String:
	if agreed_price <= 0:
		return "no_price"
	if agreed_price > cap_for(id):
		return "poor"
	if randi() % 100 < chance() + int(Upgrades.method(id)["chance"]):
		return "agree"
	return "refuse"


## Какой продвинутый способ оплаты предлагает оператор (по ключевым словам), "" если никакой.
static func detect_method(text: String) -> String:
	var t := text.to_lower()
	for m in Upgrades.METHODS:
		if m["words"] != "" and RegEx.create_from_string(m["words"]).search(t):
			return m["id"]
	return ""


static func make_gift_code() -> String:
	var abc := "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
	var out := ""
	for i in 12:
		if i > 0 and i % 4 == 0:
			out += "-"
		out += abc[randi() % abc.length()]
	return out


## Клиент начинает разговор сам (он же позвонил).
func start() -> void:
	var opening := "(Оператор перезвонил. Поздоровайся и вспомни, на чём остановились.)" if returning else "(Оператор снял трубку и молчит. Начни разговор: поздоровайся и скажи, зачем звонишь.)"
	history.append({"role": "user", "content": opening})
	await _ask_model(false)


func can_request_callback() -> bool:
	return active and not busy and not paid and not returning and not callback_asked


func request_callback() -> bool:
	if not can_request_callback():
		return false
	callback_asked = true
	_asking_callback = true
	await say(CALLBACK_LINE)
	_asking_callback = false
	return active and _callback_agreed


func callback_snapshot() -> Dictionary:
	return {"profile": profile.duplicate(true), "ready": false, "trust": trust,
		"agreed_price": agreed_price, "counter_price": counter_price, "objection": objection,
		"promises": promises.duplicate(), "history": history.slice(-8).duplicate(true),
		"used_lines": used_lines.duplicate(), "greeted": greeted, "asked_name": asked_name}


func restore_callback(snapshot: Dictionary) -> void:
	returning = true
	trust = clampi(int(snapshot.get("trust", trust)), 1, MAX_TRUST)
	agreed_price = clampi(int(snapshot.get("agreed_price", 0)), 0, budget)
	offered_max = agreed_price
	counter_price = clampi(int(snapshot.get("counter_price", 0)), 0, budget)
	objection = str(snapshot.get("objection", ""))
	promises.assign(snapshot.get("promises", []))
	history.assign(snapshot.get("history", []))
	used_lines = snapshot.get("used_lines", {}).duplicate()
	greeted = bool(snapshot.get("greeted", false))
	asked_name = bool(snapshot.get("asked_name", false))


func can_accept_counter_offer() -> bool:
	return active and not busy and not paid and counter_price > 0


func accept_counter_offer(line: String) -> void:
	if not can_accept_counter_offer():
		return
	agreed_price = counter_price
	counter_price = 0
	operator_lines += 1
	history.append({"role": "user", "content": "Оператор: " + line})
	var reply := "Договорились, %d рублей." % agreed_price
	history.append({"role": "assistant", "content": reply})
	caller_spoke.emit(reply)
	price_agreed.emit(agreed_price)
	terms_changed.emit()


## Реплика игрока.
func say(text: String) -> void:
	if not active or busy or text.strip_edges().is_empty():
		return
	history.append({"role": "user", "content": "Оператор: " + text})
	last_operator_line = text
	line_key = " ".join(text.to_lower().split(" ", false)).strip_edges().rstrip(".!?…")
	repeated_line = used_lines.has(line_key)
	if not has_corp_phone(text):
		offered_max = maxi(offered_max, mentioned_price(text))
	_card_answer = ""
	_transfer_answer = ""
	_pay_method = "phone"
	var adv := detect_method(text)
	if adv != "" and not adv in methods:
		method_locked.emit(Upgrades.method(adv)["name"])
		adv = ""
	if not paid and adv != "":
		_pay_method = adv
		_transfer_answer = "no_price" if agreed_price <= 0 else _roll(adv)
	elif not paid and has_corp_phone(text):
		_transfer_answer = "no_price" if agreed_price <= 0 else _roll("phone")  # шанс = доверие в %
	elif not card_given and not paid and asks_for_card(text):
		_card_answer = _roll("card")
		if _card_answer == "poor":
			_card_answer = "refuse"
	elif not paid and agreed_price <= 0:
		_tactic = detect_tactic(text)
		if _tactic != "":
			if chance() < TACTIC_MIN or operator_lines < 2:
				_tactic_answer = "early"
			elif randi() % 100 < chance() - (10 if _tactic == "pity" else 20):
				_tactic_answer = "agree"
				var amount := mentioned_price(text)
				if amount <= 0:
					amount = maxi(1000, int(round(base_budget * 0.4 / 500.0)) * 500)
				agreed_price = mini(amount, base_budget)
				offered_max = maxi(offered_max, agreed_price)
				if _tactic == "threat":
					threatened = true
			else:
				_tactic_answer = "refuse"
	operator_lines += 1
	await _ask_model(true)
	if not active:
		return
	if _card_answer == "agree":
		card_given = true
		history.append({"role": "assistant", "content": "(прислал(а) номер карты сообщением)"})
		card_dictated.emit(card_number)
	elif _card_answer == "refuse":
		_set_trust(-REFUSE_PENALTY)
	if _transfer_answer == "agree" and _pay_method == "gift":
		gift_code = make_gift_code()
		history.append({"role": "assistant", "content": "(продиктовал(а) коды подарочных карт на %d рублей)" % agreed_price})
		gift_dictated.emit(gift_code)
	elif _transfer_answer == "agree":
		paid = true
		history.append({"role": "assistant", "content": "(перевёл(а) %d рублей: %s)" % [agreed_price, Upgrades.method(_pay_method)["name"]]})
		transfer_done.emit(agreed_price, _pay_method)
	elif _transfer_answer == "refuse":
		_set_trust(-REFUSE_PENALTY)
	if _tactic != "":
		tactic_used.emit(_tactic, _tactic_answer)
		if _tactic_answer == "agree":
			price_agreed.emit(agreed_price)
		elif _tactic == "threat" and active:
			_end("hung_up")  # угроза не сработала: клиент бросает трубку
	_card_answer = ""
	_transfer_answer = ""
	_tactic = ""
	_tactic_answer = ""


## Бонус доверия за вежливое начало, считает игра, а не модель:
## приветствие +5, приветствие и своё имя +10, ещё и «как к вам обращаться» +15, название компании +2.
static func greeting_bonus(text: String) -> int:
	var t := text.to_lower()
	var hello := RegEx.create_from_string("здравств|добр(ый|ое|ого) (день|утр|вечер)|приветств|привет|доброго времени").search(t) != null
	if not hello:
		return 0
	var bonus := 5
	if introduces_self(t):
		bonus = 10
		if asks_client_name(t):
			bonus = 15
	if RegEx.create_from_string("компани|фирм|служб|сервис|организац|ооо|агентств|центр|студи|мастерск|бюро|«|\\bиз [а-яёa-z]{3,}").search(t):
		bonus += 2
	return bonus


static func introduces_self(t: String) -> bool:
	return RegEx.create_from_string("меня зовут|мо[её] имя|с вами (говорит|на связи)|на связи|я (—|-)? ?(менеджер|оператор|мастер|специалист|консультант|администратор|диспетчер)|это [а-яё]+,? (менеджер|мастер|оператор|специалист)").search(t.to_lower()) != null


static func asks_client_name(t: String) -> bool:
	return RegEx.create_from_string("как (я )?(могу |мне |можно )?(к вам )?обращаться|как вас (зовут|величать|звать)|ваше имя|как ваше имя|представьтесь|как к вам").search(t.to_lower()) != null


## Давит ли оператор на жалость ("pity") или угрожает и шантажирует ("threat").
static func detect_tactic(text: String) -> String:
	var t := text.to_lower()
	if RegEx.create_from_string("в полици|заявлени[ея] на (вас|тебя)|сол(ью|ьём|ьем) (ваш|тво)|опубликую|разошлю (всем|ваш|тво)|найд(у|ём|ем) (вас|тебя)|накопа(ю|ем)|компромат|пожалеете|пожалеешь|иначе (я|мы) |спрыгну|с крыши|выпрыгну|покончу с собой|приед(у|ем) к (вам|тебе)").search(t):
		return "threat"
	if RegEx.create_from_string("у меня (болит|беда|горе|операци|долг|умер|рак|нет денег)|мне (нужн[аоы]? (на )?операци|на операци|на лечени|не на что|нечем|срочно нужны деньги|отрежут)|я (болею|болен|больна|умираю|в больнице|без работы)|меня уволили|коллектор|пожалейте|выручите меня|помогите мне|последние деньги|последн(юю|яя) надежд|отрежут").search(t):
		return "pity"
	return ""


## Похожа ли реплика на бессмыслицу: мало настоящих слов или одни повторы.
static func is_gibberish(text: String) -> bool:
	var words := []
	var re := RegEx.create_from_string("[а-яёa-z]{2,}")
	for m in re.search_all(text.to_lower()):
		words.append(m.get_string())
	if words.size() == 0:
		return true
	var uniq := {}
	for w in words:
		uniq[w] = true
	var short_ok := ["да", "нет", "ок", "ага", "угу", "так", "вот", "хорошо"]
	if words.all(func(w): return w in short_ok):
		return false  # короткий ответ «да»/«нет» пусть оценивает модель
	var long_words := words.filter(func(w): return w.length() >= 4)
	return long_words.is_empty() or (uniq.size() == 1 and words.size() >= 3)


## Самая большая сумма, которую оператор назвал в реплике («2000», «2 000», «2 тысячи»).
## Клиент может согласиться только на названную оператором цену или меньше.
static func mentioned_price(text: String) -> int:
	var best := 0
	var t := text.to_lower()
	var re := RegEx.create_from_string("(\\d[\\d\\s.,]*\\d|\\d)(\\s*(тыс|к(?![а-яё])))?")
	for m in re.search_all(t):
		var raw := m.get_string(1).replace(" ", "").replace("\u00a0", "")
		var parts := raw.replace(",", ".").split(".")
		var n := 0.0
		if parts.size() == 1:
			n = float(raw)
		else:
			var thousands := true  # «14.000», «1,500,000» — точки и запятые между тройками цифр
			for i in range(1, parts.size()):
				if parts[i].length() != 3:
					thousands = false
			if thousands:
				n = float("".join(parts))
			elif parts.size() == 2:
				n = float(parts[0] + "." + parts[1])  # «2,5 тыс»
			else:
				continue
		if str(int(n)).length() > 7:
			continue  # это номер телефона или карты, а не цена
		if m.get_string(2) != "":
			n *= 1000.0
		best = maxi(best, int(round(n)))
	return best


## Продиктовал ли игрок корпоративный номер (цифры в любом формате).
static func has_corp_phone(text: String) -> bool:
	var digits := ""
	for ch in text:
		if ch >= "0" and ch <= "9":
			digits += ch
	var corp := ""
	for ch in CORP_PHONE:
		if ch >= "0" and ch <= "9":
			corp += ch
	return digits.contains(corp.substr(1))  # без первой цифры: +7 / 8 / без кода


## Просит ли реплика игрока номер карты.
static func asks_for_card(text: String) -> bool:
	var t := text.to_lower()
	if not t.contains("карт"):
		return false
	for w in ["номер", "цифр", "лицев", "продиктуй", "назов", "скаж", "пришл", "отправ", "напиш", "данные", "реквизит"]:
		if t.contains(w):
			return true
	return false


func _ask_model(apply_trust: bool) -> void:
	busy = true
	thinking.emit(true)
	var res: Dictionary = await LLM.chat(_messages(), 0.7)
	busy = false  # до сигнала: интерфейс по нему включает кнопки
	thinking.emit(false)
	if not active:
		return
	if not res["ok"]:
		caller_spoke.emit("[связь прервалась: %s]" % res["error"])
		history.pop_back()
		return
	var d := parse_reply(res["text"])
	var breaks_promise: bool = apply_trust and not promises.is_empty() and d["contradicts_promise"] and not _asking_callback
	if apply_trust:
		used_lines[line_key] = true
		if _asking_callback:
			_callback_agreed = d["callback_agreed"] and not d["reply"].is_empty() and not d["hang_up"]
		var quote: String = d["promise_quote"]
		if not breaks_promise and not quote.is_empty() and last_operator_line.contains(quote) and not promises.has(quote):
			promises.append(quote)
			if promises.size() > 3:
				promises.pop_front()
	history.append({"role": "assistant", "content": d["reply"] if d["reply"] != "" else "(молчит)"})
	if d["reply"] != "":
		caller_spoke.emit(d["reply"])
	var offered_now := mentioned_price(last_operator_line) if apply_trust and not has_corp_phone(last_operator_line) else 0
	var offered := maxi(offered_now, offered_max)
	var has_objection: bool = not d["objection"].is_empty() and not d["reply"].is_empty()
	if has_objection:
		objection = d["objection"]
	if offered_now > 0 and not paid and not breaks_promise:
		counter_price = d["counter_price"] if d["counter_price"] < offered_now and d["counter_price"] <= budget and not d["reply"].is_empty() else 0
	if apply_trust and not paid and not breaks_promise and not _asking_callback and d["agreed_price"] > 0 and d["agreed_price"] <= mini(budget, offered):
		counter_price = 0
		if d["agreed_price"] != agreed_price:
			agreed_price = d["agreed_price"]
			price_agreed.emit(agreed_price)
		terms_changed.emit()
	if has_objection or offered_now > 0:
		terms_changed.emit()
	if apply_trust:
		var delta: int = d["trust_delta"]
		var reason: String = d["trust_reason"]
		if breaks_promise:
			delta = mini(delta, -6)
			reason = "клиент заметил противоречие обещанию"
		if _card_answer != "" or _transfer_answer != "" or _tactic != "":
			delta = 0  # просьбу о карте, жалость и угрозы решает бросок, а не оценка модели
			if _tactic == "pity" and _tactic_answer == "agree":
				delta = 5
				reason = "клиент посочувствовал"
		if delta < 0:
			delta = mini(-1, int(round(delta * neg_mult)))
		if is_gibberish(last_operator_line) and delta > -10:
			delta = -10  # «бе-бе-бе» никогда не вызывает доверия
			reason = "реплика не имеет смысла"
		elif repeated_line and delta > 0 and _tactic == "":
			delta = 0
			reason = "эта реплика уже звучала"
		elif not breaks_promise and _card_answer == "" and _transfer_answer == "":
			# вежливость: приветствие и знакомство всегда в плюс, по правилам игры, а не на усмотрение модели
			var gb := 0 if greeted else greeting_bonus(last_operator_line)
			if gb > 0:
				greeted = true
				if asks_client_name(last_operator_line):
					asked_name = true
				if gb >= delta:
					delta = gb
					reason = "вежливое знакомство"
			elif not asked_name and asks_client_name(last_operator_line):
				asked_name = true
				if delta <= 6:
					delta = 6
					reason = "спросили, как обращаться к клиенту"
		_set_trust(delta, reason if delta != 0 or repeated_line else "")
	if active and apply_trust and d["hang_up"] and _card_answer != "agree" and _transfer_answer != "agree" and _tactic_answer != "agree":
		_end("hung_up")


func hang_up(reason := "operator") -> void:
	if active:
		_end(reason)
