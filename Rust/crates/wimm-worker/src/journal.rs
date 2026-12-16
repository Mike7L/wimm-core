use anyhow::{ensure, Result};
use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use std::{
    fs,
    path::{Path, PathBuf},
};
use uuid::Uuid;

#[derive(Clone, Copy, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub enum State {
    #[serde(rename = "В очереди")]
    Queued,
    #[serde(rename = "В работе")]
    Running,
    #[serde(rename = "Ответ сохранён")]
    Received,
    #[serde(rename = "Получен ответ")]
    Answered,
    #[serde(rename = "Прервано")]
    Interrupted,
    #[serde(rename = "Отменено")]
    Cancelled,
    #[serde(rename = "Ошибка")]
    Failed,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Job {
    pub id: String,
    pub created: f64,
    pub folder: String,
    pub prompt: String,
    #[serde(rename = "resumeID")]
    pub resume: Option<String>,
    pub conversation: Option<String>,
    pub state: State,
    #[serde(default)]
    pub report: String,
}
impl Job {
    pub fn path(&self) -> Result<PathBuf> {
        let url = url::Url::parse(&self.folder)?;
        ensure!(
            url.scheme() == "file" && url.host().is_none(),
            "local directory required"
        );
        url.to_file_path()
            .map_err(|_| anyhow::anyhow!("invalid path"))
    }
    fn validate(&self) -> Result<()> {
        ensure!(
            Uuid::parse_str(&self.id)?
                .hyphenated()
                .to_string()
                .to_uppercase()
                == self.id,
            "noncanonical run ID"
        );
        if let Some(id) = &self.resume {
            Uuid::parse_str(id)?;
        }
        ensure!(
            !self.prompt.trim().is_empty() && self.prompt.len() <= 8000,
            "bad prompt"
        );
        self.path()?;
        Ok(())
    }
}

pub struct Journal(Connection);
impl Journal {
    pub fn open(path: &Path) -> Result<Self> {
        let mut db = Connection::open(path)?;
        db.busy_timeout(std::time::Duration::ZERO)?;
        db.execute_batch("PRAGMA locking_mode=EXCLUSIVE; PRAGMA synchronous=FULL;")?;
        let tx = db.transaction_with_behavior(rusqlite::TransactionBehavior::Exclusive)?;
        let version: i32 = tx.query_row("PRAGMA user_version", [], |r| r.get(0))?;
        if version == 0 {
            tx.execute_batch("CREATE TABLE runs(id TEXT PRIMARY KEY,payload TEXT NOT NULL); PRAGMA user_version=1;")?;
            let old = path.with_extension("json");
            if old.try_exists()? {
                let jobs: Vec<Job> = serde_json::from_slice(&fs::read(old)?)?;
                for job in jobs.iter().rev() {
                    Self::insert(&tx, job)?;
                }
            }
        } else {
            ensure!(version == 1, "unsupported journal");
        }
        tx.execute_batch(
            "CREATE TABLE IF NOT EXISTS execution_v1(
                id TEXT PRIMARY KEY, revision INTEGER NOT NULL, payload TEXT NOT NULL);
             CREATE INDEX IF NOT EXISTS runs_by_state ON runs(json_extract(payload,'$.state'));",
        )?;
        tx.commit()?;
        let journal = Self(db);
        for mut job in journal.list()? {
            match job.state {
                State::Running => {
                    job.state = State::Interrupted;
                    job.report =
                        "Результат неизвестен. Проверь сессию перед новой попыткой.".into();
                }
                State::Received => job.state = State::Answered,
                _ => continue,
            }
            journal.save(&job)?;
        }
        Ok(journal)
    }
    // Studio owns the contract reducer. This connection is the single durable
    // writer for both queues. Remote attempts must never enter the agy FIFO.
    pub fn executions(&self) -> Result<Vec<serde_json::Value>> {
        let mut stmt = self
            .0
            .prepare("SELECT payload FROM execution_v1 ORDER BY rowid")?;
        let rows = stmt.query_map([], |r| r.get::<_, String>(0))?;
        rows.map(|row| Ok(serde_json::from_str(&row?)?)).collect()
    }

    pub fn put_execution(&self, record: &serde_json::Value) -> Result<()> {
        let id = record["request"]["runID"]
            .as_str()
            .ok_or_else(|| anyhow::anyhow!("runID"))?;
        Uuid::parse_str(id)?;
        let revision = record["revision"]
            .as_i64()
            .ok_or_else(|| anyhow::anyhow!("revision"))?;
        let payload = serde_json::to_string(record)?;
        ensure!(payload.len() <= 512 * 1024, "execution too large");
        let changed = if revision == 1 {
            self.0.execute(
                "INSERT OR IGNORE INTO execution_v1 VALUES(?1,1,?2)",
                params![id, payload],
            )?
        } else {
            self.0.execute("UPDATE execution_v1 SET revision=?2,payload=?3
                WHERE id=?1 AND revision=?2-1 AND json_extract(payload,'$.request')=json_extract(?3,'$.request')",
                params![id,revision,payload])?
        };
        ensure!(changed == 1, "stale execution");
        Ok(())
    }
    fn insert(db: &Connection, j: &Job) -> Result<()> {
        db.execute(
            "INSERT INTO runs(id,payload) VALUES(?1,?2)",
            params![j.id, serde_json::to_string(j)?],
        )?;
        Ok(())
    }
    pub fn list(&self) -> Result<Vec<Job>> {
        let mut stmt = self
            .0
            .prepare("SELECT id,payload FROM runs ORDER BY rowid")?;
        let mut rows = stmt.query([])?;
        let mut jobs = vec![];
        while let Some(row) = rows.next()? {
            let job: Job = serde_json::from_str(&row.get::<_, String>(1)?)?;
            ensure!(row.get::<_, String>(0)? == job.id, "invalid journal");
            jobs.push(job);
        }
        Ok(jobs)
    }
    pub fn enqueue(&self, j: &Job) -> Result<bool> {
        j.validate()?;
        ensure!(
            j.state == State::Queued && j.report.is_empty() && j.conversation.is_none(),
            "invalid new job"
        );
        if let Some(prior) = self.get(&j.id)? {
            ensure!(
                prior.folder == j.folder && prior.prompt == j.prompt && prior.resume == j.resume,
                "conflicting delivery"
            );
            return Ok(false);
        }
        Self::insert(&self.0, j)?;
        Ok(true)
    }
    pub fn get(&self, id: &str) -> Result<Option<Job>> {
        let payload: Option<String> = self
            .0
            .query_row("SELECT payload FROM runs WHERE id=?1", [id], |row| {
                row.get(0)
            })
            .optional()?;
        Ok(payload.map(|s| serde_json::from_str(&s)).transpose()?)
    }
    pub fn next(&self) -> Result<Option<Job>> {
        let payload: Option<String> = self
            .0
            .query_row(
                "SELECT payload FROM runs WHERE json_extract(payload,'$.state')='В очереди'
             ORDER BY rowid LIMIT 1",
                [],
                |row| row.get(0),
            )
            .optional()?;
        Ok(payload.map(|s| serde_json::from_str(&s)).transpose()?)
    }
    fn save(&self, j: &Job) -> Result<()> {
        ensure!(
            self.0.execute(
                "UPDATE runs SET payload=?1 WHERE id=?2",
                params![serde_json::to_string(j)?, j.id]
            )? == 1,
            "missing attempt"
        );
        Ok(())
    }
    // The exclusive connection serializes check and update. The commit
    // precedes spawn, including the crash window before the first CLI event.
    pub fn claim(&self, id: &str) -> Result<Option<Job>> {
        let Some(mut job) = self.next()? else {
            return Ok(None);
        };
        if job.id != id {
            return Ok(None);
        }
        job.validate()?;
        job.state = State::Running;
        self.save(&job)?;
        Ok(Some(job))
    }
    pub fn bind(&self, id: &str, session: &str) -> Result<Job> {
        Uuid::parse_str(session)?;
        let mut j = self
            .get(id)?
            .ok_or_else(|| anyhow::anyhow!("missing attempt"))?;
        ensure!(
            j.state == State::Running
                && j.resume.as_deref().is_none_or(|s| s == session)
                && j.conversation.as_deref().is_none_or(|s| s == session),
            "session mismatch"
        );
        j.conversation = Some(session.into());
        self.save(&j)?;
        Ok(j)
    }
    pub fn receive(&self, id: &str, session: &str, text: &str) -> Result<Job> {
        let mut j = self
            .get(id)?
            .ok_or_else(|| anyhow::anyhow!("missing attempt"))?;
        ensure!(
            j.conversation.as_deref() == Some(session),
            "session mismatch"
        );
        if j.state == State::Running {
            j.report = text.into();
            j.state = State::Received;
            self.save(&j)?;
        }
        ensure!(
            matches!(j.state, State::Received | State::Answered) && j.report == text,
            "conflicting result"
        );
        Ok(j)
    }
    pub fn acknowledge(&self, mut job: Job) -> Result<Job> {
        if job.state == State::Received {
            job.state = State::Answered;
            self.save(&job)?;
        }
        Ok(job)
    }
    pub fn stop(&self, id: &str, state: State, message: &str) -> Result<Job> {
        let mut j = self
            .get(id)?
            .ok_or_else(|| anyhow::anyhow!("missing attempt"))?;
        ensure!(
            j.state == State::Running || (j.state == State::Queued && state == State::Cancelled),
            "invalid stop"
        );
        j.state = state;
        j.report = message.into();
        self.save(&j)?;
        Ok(j)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn fixture() -> (PathBuf, Job) {
        let dir = std::env::temp_dir().join(format!(
            "wimm-journal-{}-{:?}",
            std::process::id(),
            std::thread::current().id()
        ));
        fs::create_dir(&dir).unwrap();
        let job = Job {
            id: "A1234567-0000-0000-0000-000000000001".into(),
            created: 1.,
            folder: "file:///tmp/".into(),
            prompt: "fixture".into(),
            resume: None,
            conversation: None,
            state: State::Queued,
            report: String::new(),
        };
        (dir.join("history.sqlite3"), job)
    }
    #[test]
    fn lost_ack_is_idempotent() -> Result<()> {
        let (path, job) = fixture();
        let session = "aaaaaaaa-1111-2222-3333-444444444444";
        {
            let db = Journal::open(&path)?;
            assert!(Journal::open(&path).is_err());
            assert!(db.enqueue(&job)?);
            assert!(db.claim(&job.id)?.is_some());
            assert!(!db.enqueue(&job)?);
            assert!(db.claim(&job.id)?.is_none());
            let mut conflict = job.clone();
            conflict.prompt = "other".into();
            assert!(db.enqueue(&conflict).is_err());
            db.bind(&job.id, session)?;
            db.receive(&job.id, session, "ok")?;
        }
        let db = Journal::open(&path)?;
        assert!(!db.enqueue(&job)?);
        assert!(db.claim(&job.id)?.is_none());
        assert_eq!(db.receive(&job.id, session, "ok")?.state, State::Answered);
        assert!(db.receive(&job.id, session, "different").is_err());
        assert_eq!(db.list()?.len(), 1);
        drop(db);
        fs::remove_dir_all(path.parent().unwrap())?;
        Ok(())
    }
    #[test]
    fn intent_never_reenters_queue() -> Result<()> {
        let (path, job) = fixture();
        let db = Journal::open(&path)?;
        db.enqueue(&job)?;
        db.claim(&job.id)?;
        drop(db);
        let db = Journal::open(&path)?;
        assert_eq!(db.list()?[0].state, State::Interrupted);
        assert!(db.claim(&job.id)?.is_none());
        drop(db);
        fs::remove_dir_all(path.parent().unwrap())?;
        Ok(())
    }
}
