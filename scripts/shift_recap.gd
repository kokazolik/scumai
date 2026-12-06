extends RefCounted
class_name ShiftRecap
## Запись всех разговоров смены и «прикольные моменты» в конце.
## Лог смены: массив звонков {name, age, outcome, money, lines: [[кто, текст], ...]}.

const MAX_CHARS := 9000  # сколько текста смены отдаём модели


static func review(log: Array, earned: int, quota: int) -> Array:
	var best := {}
	var missed := {}
	var unpaid := {}
	var best_deal := {}
	var paid_calls := 0
	for call: Dictionary in log:
		var paid := int(call.get("money", 0))
		if paid > 0:
			paid_calls += 1
			if paid > int(best_deal.get("money", 0)):
				best_deal = call
		elif int(call.get("agreed_price", 0)) > int(unpaid.get("agreed_price", 0)):
			unpaid = call
		for event: Dictionary in call.get("trust_events", []):
			var delta := int(event.get("delta", 0))
			if delta > int(best.get("delta", 0)):
				best = event
			if delta < int(missed.get("delta", 0)) and paid == 0:
				missed = event
	var cards: Array = []
	if not best.is_empty():
		cards.append({"title": "Лучшая реплика", "quote": best["line"],
			"comment": "+%d доверия · %s." % [best["delta"], best["reason"]]})
	elif not best_deal.is_empty():
		cards.append({"title": "Лучшая сделка", "quote": "",
			"comment": "%s · получено %d ₽." % [best_deal["name"], best_deal["money"]]})
	if not unpaid.is_empty():
		cards.append({"title": "Упущенная сделка", "quote": "",
			"comment": "%s согласился на %d ₽, но звонок закончился без оплаты." % [unpaid["name"], unpaid["agreed_price"]]})
	elif not missed.is_empty():
		cards.append({"title": "Упущенная возможность", "quote": missed["line"],
			"comment": "%d доверия · %s." % [missed["delta"], missed["reason"]]})
	var result := "Звонков с оплатой · %d из %d." % [paid_calls, log.size()]
	if earned < quota:
		result += " До плана не хватило %d ₽." % (quota - earned)
	elif earned > quota:
		result += " План превышен на %d ₽." % (earned - quota)
	if not best_deal.is_empty():
		result += " Самая крупная сделка принесла %d ₽." % best_deal["money"]
	cards.append({"title": "Результат смены", "quote": "", "comment": result})
	return cards


static func transcript(log: Array) -> String:
	var parts := []
	for i in log.size():
		var c: Dictionary = log[i]
		var t := "### Звонок %d: %s, %d лет. Итог: %s" % [i + 1, c["name"], c["age"], c["outcome"]]
		for l in c["lines"]:
			t += "\n%s: %s" % [l[0], l[1]]
		parts.append(t)
	var s := "\n\n".join(parts)
	if s.length() > MAX_CHARS:
		s = s.substr(s.length() - MAX_CHARS)
	return s


## Просит модель найти 3-5 смешных моментов. Возвращает массив {title, quote, comment}.
static func find_moments(log: Array) -> Array:
	var talk := 0
	for c in log:
		talk += c["lines"].size()
	if talk < 2:
		return []
	var sys := """Ты ведёшь ностальгическую рубрику «Лучшие моменты смены» в сатирической игре про телефонную контору-лохотрон.
Оператор (игрок, в логе «Вы») впаривает звонящим выдуманные услуги. Тебе дают записи разговоров за смену.
Найди 3-5 самых смешных, абсурдных или неловких моментов: странные выдуманные услуги, нелепые аргументы,
внезапные реакции клиентов, провалы и триумфы. Например: «Продал бабушке моральную поддержку за 3 000 ₽».
Для каждого момента:
- title: короткий смешной заголовок в прошедшем времени, до 60 символов;
- quote: точная короткая цитата из лога (до 140 символов), с именем говорящего в начале: «Имя: текст»;
- comment: одна тёплая ироничная фраза, как будто вспоминаешь это с улыбкой, до 120 символов.
Пиши по-русски. Не выдумывай реплик, которых нет в логе.
Ответь строго JSON без пояснений: {"moments":[{"title":"...","quote":"...","comment":"..."}]}"""
	var res: Dictionary = await LLM.chat([
		{"role": "system", "content": sys},
		{"role": "user", "content": transcript(log)},
	], 0.9, 900, 2)
	if not res["ok"]:
		return []
	return parse(str(res["text"]))


static func parse(raw: String) -> Array:
	var a := raw.find("{")
	var b := raw.rfind("}")
	if a == -1 or b <= a:
		return []
	var d = JSON.parse_string(raw.substr(a, b - a + 1))
	if not (d is Dictionary) or not (d.get("moments") is Array):
		return []
	var out := []
	for m in d["moments"]:
		if m is Dictionary and str(m.get("title", "")) != "":
			out.append({"title": str(m["title"]), "quote": str(m.get("quote", "")), "comment": str(m.get("comment", ""))})
	return out.slice(0, 5)
