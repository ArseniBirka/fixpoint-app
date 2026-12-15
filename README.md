# FixPoint

Мобильное приложение сервисного центра по ремонту смартфонов, ноутбуков и планшетов (Тбилиси).
Устанавливается на iPhone как приложение (Safari → «На экран Домой»), работает и на компьютере.

**Открыть:** https://arsenibirka.github.io/fixpoint-app/

## Что умеет

| Роль | Возможности |
|---|---|
| Новый пользователь | регистрация по почте и паролю, подтверждение по письму, анкета клиента |
| Клиент | мои заказы и статусы, запись на ремонт с фото, свои устройства, прайс, отзыв, QR-код заказа |
| Сотрудник | все заказы по этапам, смена статуса, мастер, услуга, скидка, QR-сканер, карта выездов с GPS-отметкой, склад, аналитика, журнал автоматизаций |
| Директор | всё выше + сотрудники, согласование скидок, подключение flow |

ИИ (Gemini через сценарии Make): диагноз по фото поломки, письмо клиенту, тональность отзывов, распознавание накладной, недельные выводы.

## Устройство

| Office 365 | Аналог в FixPoint |
|---|---|
| Power Apps | это приложение (PWA) |
| Dataverse / Azure SQL | Supabase PostgreSQL (`supabase/schema.sql`) |
| Entra ID (учётные записи) | Supabase Auth: почта + пароль + письмо-подтверждение |
| Безопасность SharePoint | Row Level Security в PostgreSQL |
| Power Automate | Make (14 flow, события приходят из базы) |
| AI Builder | Google Gemini |
| Power BI | экран «Аналитика» (Chart.js по представлениям SQL) |

## Развёртывание

1. Supabase → SQL Editor → выполнить `supabase/schema.sql`, затем `update employees set email = '<почта директора>' where id = 'E01';`
2. В `config.js` указать адрес проекта и публичный anon-ключ.
3. GitHub → Settings → Pages → Deploy from branch `main`, папка `/ (root)`.
4. Supabase → Authentication → URL Configuration → Site URL = адрес GitHub Pages.
