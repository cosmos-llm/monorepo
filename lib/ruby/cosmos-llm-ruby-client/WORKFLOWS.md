# Agent workflows in plain Ruby

`Chat` has no workflow DSL. It gives you the loop as separate verbs, and a
workflow is ordinary Ruby around them:

| Verb | Does |
|---|---|
| `ask_later(text)` | adds a user message, nothing else |
| `generate` | one request; the reply's tool calls are not run |
| `run_tools` | runs what the open calls allow; asks nothing |
| `step` | whichever of `generate` / `run_tools` comes next |
| `complete` | `step` until the chat is complete, waits, halts or hits `max_steps` |
| `ask(text)` | `ask_later(text)` then `complete` |

`chat.phase` says what comes next, read from the transcript alone:
`:needs_generate`, `:needs_tools`, `:waiting` (an approval, a question or a
task), `:tool_calls` (calls with no handler; answer them with
`add_tool_result`), `:complete`, `:halted` (a tool returned a halt) or
`:aborted`. Since nothing else is stored, `chat.to_h` taken between any two
verbs can be restored with `Chat.from_h` and carried on in another process.

Adding a user message while tool calls are open raises
`Cosmos::Llm::HistoryError` (kind `:dangling_tool_use`): answer, approve or
decline the calls first.

The examples use a support desk: tickets come in, a model triages them, and
tools look things up in the order system.

## One model turn per job

Run the model in one background job and the tools in another, for example
because the tools need a different queue or machine.

```ruby
class TriageTurnJob
  def perform(ticket_id)
    chat = load_chat(ticket_id)
    chat.generate
    save_chat(ticket_id, chat)
    TriageToolsJob.perform_later(ticket_id) if chat.phase == :needs_tools
  end
end

class TriageToolsJob
  def perform(ticket_id)
    chat = load_chat(ticket_id).run_tools
    save_chat(ticket_id, chat)
    TriageTurnJob.perform_later(ticket_id) if chat.phase == :needs_generate
  end
end

def load_chat(id)
  Cosmos::Llm::Chat.from_h(JSON.parse(Ticket.find(id).chat_json), api_key: ENV['ANTHROPIC_API_KEY'])
                   .with_tools(OrderLookup, RefundPolicy)
end

def save_chat(id, chat) = Ticket.find(id).update!(chat_json: chat.to_json)
```

Tools are not saved in `to_h` (they are code), so give them again after
`from_h`.

## Looking at a turn before its tools run

```ruby
chat.ask_later(ticket.body)
reply = chat.generate
big = reply.tool_calls.find { |call| call.name == 'issue_refund' && call.input['amount'] > 500 }
chat.add_tool_result(big.id, 'Refunds over 500 need a supervisor.', is_error: true) if big
chat.complete # runs the other calls, then asks the model again
```

For a rule that applies to every call, `with_approval_policy` (or the
tool's `requires_approval`) is the better place: the chat then waits
(`:waiting`) until someone calls `approve` or `decline`.

## Ending the turn from a tool

A tool that has done the job can say so, and the chat stops without asking
the model to write a summary of it:

```ruby
class EscalateTicket < Cosmos::Llm::Tool::Base
  description 'Hands the ticket to a person'
  string :reason, required: true

  def execute(reason:)
    Escalations.create!(ticket: current_ticket, reason: reason)
    halt("Escalated: #{reason}")
  end
end

result = chat.ask(ticket.body)   # the halting tool's result message
chat.halted?                     # => true
```

Other calls of the same turn still run; the turn ends once all of them have
results. The next user message starts a new turn. In `Tool::Loop.run`, a
halt ends the run with reason `:finished`, and `result[:halted]` holds its
text. A plain client tool returns `Cosmos::Llm::ToolHalt.new(content)`.

## Routing

Pick the agent with a cheap call, then hand the question to it:

```ruby
ROUTES = {
  'billing' => -> { Cosmos::Llm.chat(provider: :anthropic, model: 'claude-sonnet-4-6')
                                .with_instructions(BILLING_PROMPT).with_tools(OrderLookup, RefundPolicy) },
  'shipping' => -> { Cosmos::Llm.chat(provider: :openai, model: 'gpt-4o')
                                 .with_instructions(SHIPPING_PROMPT).with_tools(TrackParcel) }
}.freeze

route = Cosmos::Llm.chat(provider: :openai, model: 'gpt-4o-mini')
                   .with_schema(type: 'object', properties: { team: { enum: ROUTES.keys } }, required: ['team'])
                   .ask(ticket.body).text
answer = ROUTES.fetch(JSON.parse(route)['team']).call.ask(ticket.body)
```

## Handoff mid-conversation

A chat's history moves to another model, or another set of tools, as is:

```ruby
chat = Cosmos::Llm.chat(provider: :openai, model: 'gpt-4o-mini').with_tools(OrderLookup)
chat.ask(ticket.body)

if chat.messages.last.text.include?('[needs refund]')
  chat.with_model('claude-sonnet-4-6', provider: :anthropic)
      .with_instructions(REFUND_PROMPT)
      .with_tools(OrderLookup, IssueRefund)
      .ask('Please handle the refund.')
end
```

Hand off between verbs only when `chat.phase` is `:complete` or
`:needs_generate`, so no call is left half done.

## Fan-out and fan-in

Run independent chats in threads and join the answers in a last call:

```ruby
questions = ['What did the customer order?', 'Was it delivered?', 'Did they ask for a refund before?']
notes = questions.map do |question|
  Thread.new do
    Cosmos::Llm.chat(provider: :openai, model: 'gpt-4o-mini').with_tools(OrderLookup)
               .ask("#{question}\n\nTicket:\n#{ticket.body}").text
  end
end.map(&:value)

summary = Cosmos::Llm.chat(provider: :anthropic, model: 'claude-sonnet-4-6')
                     .ask("Write a reply to the customer from these notes:\n#{notes.join("\n")}").text
```

Each thread has its own `Chat`; a `Chat` is not meant to be shared between
threads.

## Evaluator and optimizer

One chat writes, another judges, and the writer revises until the judge
passes it or the rounds run out:

```ruby
writer = Cosmos::Llm.chat(provider: :anthropic, model: 'claude-sonnet-4-6').with_instructions(REPLY_PROMPT)
judge = Cosmos::Llm.chat(provider: :openai, model: 'gpt-4o')
                   .with_schema(type: 'object', required: %w[pass feedback],
                                properties: { pass: { type: 'boolean' }, feedback: { type: 'string' } })

draft = writer.ask(ticket.body).text
3.times do
  verdict = JSON.parse(judge.ask("Ticket:\n#{ticket.body}\n\nReply:\n#{draft}").text)
  break if verdict['pass']

  draft = writer.ask("Revise it: #{verdict['feedback']}").text
end
```

`judge` keeps its history across rounds, so it sees its earlier feedback.
Start a new judge chat each round if you want independent verdicts.

## The tool loop as verbs

`Tool::Loop.run` is `Tool::Loop.start(...).complete`. `start` returns a
`Loop::Run` with the same verbs, for runs that need the loop guard, the
`session` / `budget` checks and the `events:` log:

```ruby
run = Cosmos::Llm::Tool::Loop.start(client: client, tools: registry, user: ticket.body, max_steps: 8)
until run.done?
  reply = run.generate
  break if run.done?

  log_planned_calls(reply.tool_calls)
  run.run_tools # runs the calls, then checks the session, loop guard, budget and step cap
end
run.result # => { text:, reason:, steps_taken:, halted:, chat:, ... }
```

A `Run` keeps its counters in memory, so it continues in the same process
only. To pause for a person across processes, use a `Chat`.
