# KAN-188 WS4 item 23: a monthly cost limit for the whole sandbox account, with mail before it is reached. AWS Budgets
# only warns; it does not stop anything. Turning Lab provisioning off (moks-cms kill switch) and the sweeper are what
# stop spend. Budgets are free for the first two per account.
resource "aws_budgets_budget" "sandbox" {
  count        = var.budget_email == null ? 0 : 1
  name         = "moks-lab-sandbox-monthly"
  budget_type  = "COST"
  limit_amount = tostring(var.monthly_budget_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 80
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_email_addresses = [var.budget_email]
  }

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "FORECASTED"
    subscriber_email_addresses = [var.budget_email]
  }
}
