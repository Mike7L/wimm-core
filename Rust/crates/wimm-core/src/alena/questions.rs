//! The questions that wait for the user's answer, in `secretary/review_queue.md`: the items of the list under
//! «Открытые вопросы», each with a number of its own.
//!
//! An item can offer answers as a list below it (`- a) …`) and recommend one of them (`- Рекомендую: b — …`).

use std::collections::HashSet;

use crate::document::LINE_ENDS;

const OPEN: &str = "открытые вопросы";
const RECOMMENDS: [&str; 3] = ["рекомендую", "рекомендация", "recommend"];

#[derive(Debug, PartialEq)]
pub(crate) struct Question {
    pub(crate) number: i64,
    pub(crate) text: String,
    /// Key and label of every answer. Empty when the user answers in his own words.
    pub(crate) options: Vec<(String, String)>,
    /// The key of one of them.
    pub(crate) recommend: Option<String>,
}

/// The open questions, the newest first.
pub(crate) fn open_questions(queue: &str) -> Vec<Question> {
    let mut is_open = false;
    let mut items: Vec<Item> = Vec::new();
    for line in queue.split(LINE_ENDS) {
        if line.starts_with("## ") {
            is_open = line.to_lowercase().contains(OPEN);
            continue;
        }
        let trimmed = line.trim_matches(is_space);
        if !is_open || trimmed.is_empty() {
            continue;
        }
        let last = items.last_mut();
        if let Some(body) = trimmed.strip_prefix("- ") {
            let indent = line.chars().take_while(|c| matches!(c, ' ' | '\t')).count();
            match last {
                Some(item) if !item.text.is_empty() && indent > item.indent && !is_question(&plain(body)) => item.add(&plain(body)),
                _ => items.push(Item { text: body.to_string(), indent, ..Item::default() }),
            }
        } else if let Some(item) = last.filter(|_| line.starts_with(' ')) {
            item.go_on(trimmed);
        } else {
            // Prose between the items ends the one above.
            items.push(Item::default());
        }
    }
    let mut seen = HashSet::new();
    let mut questions: Vec<Question> = items.into_iter().filter_map(Item::question).filter(|q| seen.insert(q.number)).collect();
    questions.sort_by_key(|question| std::cmp::Reverse(question.number));
    questions
}

/// What a line without a dash continues.
#[derive(Default)]
enum Last {
    #[default]
    Text,
    Option,
    Other,
}

#[derive(Default)]
struct Item {
    text: String,
    indent: usize,
    options: Vec<(String, String)>,
    recommend: Option<String>,
    last: Last,
}

impl Item {
    /// A line of the list below the question. Reasons, pros and cons are not read out.
    fn add(&mut self, line: &str) {
        self.last = Last::Other;
        if let Some(key) = recommended(line) {
            self.recommend = Some(key);
        } else if let Some(option) = option(line) {
            self.options.push(option);
            self.last = Last::Option;
        }
    }

    fn go_on(&mut self, line: &str) {
        match (&self.last, self.options.last_mut()) {
            (Last::Text, _) => self.text = format!("{} {line}", self.text),
            (Last::Option, Some((_, label))) => *label = format!("{label} {}", plain(line)),
            _ => {}
        }
    }

    fn question(self) -> Option<Question> {
        let text = self.text.replace("**", "");
        let (number, text) = numbered(&text)?;
        // The number written twice is a slip of the pen.
        let text = numbered(text).filter(|(again, _)| *again == number).map_or(text, |(_, text)| text);
        let keys: HashSet<&String> = self.options.iter().map(|(key, _)| key).collect();
        let is_choice = keys.len() >= 2 && keys.len() == self.options.len();
        let recommend = self.recommend.filter(|key| is_choice && keys.contains(key));
        let text = text.trim_matches(is_space).to_string();
        Some(Question { number, text, recommend, options: if is_choice { self.options } else { Vec::new() } })
    }
}

/// `Q12. text` → 12 and the text.
fn numbered(text: &str) -> Option<(i64, &str)> {
    let rest = text.strip_prefix('Q')?;
    let (digits, rest) = rest.split_at(rest.bytes().take_while(u8::is_ascii_digit).count());
    Some((digits.parse().ok()?, rest.strip_prefix('.')?.trim_start()))
}

fn is_question(line: &str) -> bool {
    line.strip_prefix(['Q', 'q']).is_some_and(|rest| {
        let after = rest.trim_start_matches(|c: char| c.is_ascii_digit());
        after.len() < rest.len() && after.starts_with('.')
    })
}

/// `a) text` → `a` and the text.
fn option(line: &str) -> Option<(String, String)> {
    let (key, text) = line.split_once(')')?;
    let label = text.trim();
    (is_key(key) && text.starts_with(char::is_whitespace) && !label.is_empty()).then(|| (key.to_lowercase(), label.to_string()))
}

/// `Рекомендую: b — reason` → `b`.
fn recommended(line: &str) -> Option<String> {
    let line = line.to_lowercase();
    let rest = RECOMMENDS.iter().find_map(|word| line.strip_prefix(word)?.trim_start().strip_prefix(':'))?.trim_start();
    let (key, rest) = rest.split_at(rest.find(|c: char| !c.is_alphanumeric()).unwrap_or(rest.len()));
    let rest = rest.strip_prefix(')').unwrap_or(rest);
    let is_end = |c: char| c.is_whitespace() || "—–:.,-".contains(c);
    (is_key(key) && (rest.is_empty() || rest.starts_with(is_end))).then(|| key.to_string())
}

fn is_key(key: &str) -> bool {
    (1..=3).contains(&key.chars().count()) && key.chars().all(char::is_alphanumeric)
}

fn plain(text: &str) -> String {
    text.replace("**", "").trim_matches(is_space).to_string()
}

fn is_space(c: char) -> bool {
    c == '\u{200B}' || c.is_whitespace() && !LINE_ENDS.contains(&c)
}

#[cfg(test)]
mod tests {
    use super::*;

    const QUEUE: &str = "# Очередь проверки

## Открытые вопросы

- **Q58. Работа.** Куда поставить абзац про клуб? [S12]
  - a) Оставить в «Работе»
    - плюс: рядом с датами
    - минус: глава уже длинная
  - b) Перенести в «Друзья»,
    где уже есть история клуба
  - Рекомендую: b — там читатель её ищет.
- Q57. Как звали собаку Лены Орловой?
  продолжение вопроса [S3]
- Q56. Один вариант не делает вопрос выбором.
  - a) Только так
- Q55. Рекомендация без такого варианта.
  - 1) Да
  - 2) Нет
  - Рекомендую: 3 — так проще.

## Закрытые

- Q1. Старый вопрос
  - a) Да
  - b) Нет
";

    fn options(pairs: &[(&str, &str)]) -> Vec<(String, String)> {
        pairs.iter().map(|(key, label)| (key.to_string(), label.to_string())).collect()
    }

    fn one(item: &str) -> Question {
        let mut found = open_questions(&format!("## Открытые вопросы\n\n{item}\n"));
        assert_eq!(found.len(), 1, "{item}");
        found.remove(0)
    }

    #[test]
    fn questions_come_with_their_answers_and_the_advice() {
        let found = open_questions(QUEUE);
        assert_eq!(found.iter().map(|q| q.number).collect::<Vec<_>>(), [58, 57, 56, 55]);
        assert_eq!(found[0].text, "Работа. Куда поставить абзац про клуб? [S12]");
        assert_eq!(found[0].options, options(&[
            ("a", "Оставить в «Работе»"), ("b", "Перенести в «Друзья», где уже есть история клуба"),
        ]));
        assert_eq!(found[0].recommend.as_deref(), Some("b"));
        assert_eq!(found[1].text, "Как звали собаку Лены Орловой? продолжение вопроса [S3]");
        assert_eq!((found[2].text.as_str(), found[2].options.len()), ("Один вариант не делает вопрос выбором.", 0));
        assert_eq!((found[3].options.len(), &found[3].recommend), (2, &None));
    }

    #[test]
    fn what_begins_an_item_and_what_does_not() {
        let numbers = |queue: &str| open_questions(queue).iter().map(|q| q.number).collect::<Vec<_>>();
        assert_eq!(numbers("## Открытые вопросы\n\n- Тема\n  - Q7. Вложенный вопрос?\n"), [7]);
        assert_eq!(numbers("## ОТКРЫТЫЕ ВОПРОСЫ к Мише\r\n\r\n- Q2. А?\r\n- Q3. Б?\r\n"), [3, 2]);
        assert_eq!(numbers("- Q1. До заголовка\n## Открытые вопросы\n- Q2. А?\n### Ниже\n- Q3. Б?\n## Другое\n- Q4. В?"), [3, 2]);
        // The first of two with one number; `q` and a number without a dot are none.
        assert_eq!(open_questions("## Открытые вопросы\n- Q2. А?\n- Q2. Б?\n- q3. В?\n- Q4 Г?")[0].text, "А?");
        assert_eq!(numbers("## Открытые вопросы\n- Q2. А?\n- q3. В?\n- Q4 Г?\n- Q99999999999999999999. Д?"), [2]);
        assert_eq!(numbers(""), [0i64; 0]);
    }

    #[test]
    fn prose_ends_an_item() {
        let found = one("- Q5. Куда?\nПроза.\n  - a) Раз\n  - b) Два");
        assert_eq!((found.text.as_str(), found.options.len()), ("Куда?", 0));
    }

    #[test]
    fn an_answer_needs_a_short_key_of_its_own() {
        assert_eq!(one("- Q5. Q5. Куда?\n  - A)  Раз\n  - Б) Два").options, options(&[("a", "Раз"), ("б", "Два")]));
        for answers in ["- a) Раз\n  - A) Два", "- abcd) Раз\n  - b) Два", "- a)Раз\n  - b) Два", "- a) Раз\n  - b)"] {
            assert_eq!(one(&format!("- Q5. Куда?\n  {answers}")).options, [], "{answers}");
        }
        // Below the reason nothing is added to an answer.
        let found = one("- Q5. Куда?\n  - a) Раз\n    - минус: долго\n      и дорого\n  - b) Два\n  - Рекомендую: a\n    потому что");
        assert_eq!(found.options, options(&[("a", "Раз"), ("b", "Два")]));
    }

    #[test]
    fn the_advice_names_a_key() {
        let advice = |line: &str| one(&format!("- Q5. Куда?\n  - a) Раз\n  - b) Два\n  - {line}")).recommend;
        for line in ["Рекомендую: b", "**Рекомендация:** B) — так", "recommend : b, why", "РЕКОМЕНДУЮ:b так", "Рекомендую: b)"] {
            assert_eq!(advice(line).as_deref(), Some("b"), "{line}");
        }
        for line in ["Рекомендую b", "Рекомендую: вариант b", "Рекомендую: b)так", "Рекомендую:", "Рекомендую: c"] {
            assert_eq!(advice(line), None, "{line}");
        }
    }
}
