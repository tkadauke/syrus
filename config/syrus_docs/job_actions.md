# Job actions

On a Job page, Actions uses the Job in view. Elsewhere, choose an eligible
Job by title or identifier. Check the identifier before confirming. If the Job
changes or you lose access, reopen Actions to refresh the choices.

- Anyone who can view the Job can copy its identifier or link and pin or
  unpin it for themselves. Repository writers can claim unclaimed work.
  Release claim asks for confirmation. Claiming does not transfer execution
  ownership. Only administrators can assign an owner.
- Execution owners and administrators can change priority or provider, manage
  attachments and dependencies, and inspect **Explain why stuck**. Urgent
  priority and attachment removal require review. Tags belong to the person
  applying them.
- **Start discussion** opens a linked chat for a Job without a discussion or
  source chat. **Explain failure** prepares an editable question about a failed
  Job. **Give feedback** starts another attempt on an implemented or failed Job
  once any earlier feedback attempt finishes. **Answer agent question** is
  available while a question is open.
- **Assign to epic** requires write access and an active Epic in the same
  repository for the same user. A Job cannot depend on its own Epic or join
  an Epic it depends on. **Replace dependency** preserves the completion
  requirement and keeps the original dependency if the replacement would
  create a cycle. Review removals and stack base changes carefully because
  they can release waiting work.
- **Mark valid** returns duplicate or already implemented work to the queue
  after confirmation. **Choose delivery track** changes the destination for
  future work before approval or landing.
- When reversal is enabled, **Plan reversal** previews the effects of undoing
  a landed Job. **Unland job** requires reviewing the plan and confirming a
  rollback Job. **Move reference** requires a configured upstream export.
  Review the source and destination before choosing **Send upstream**.
