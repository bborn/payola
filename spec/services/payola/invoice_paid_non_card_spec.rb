require "spec_helper"

module Payola
  # Invoices paid by bank debit (ACH / us_bank_account, SEPA, Link, ...) come
  # back with a charge whose payment_method_details has no `card` key and whose
  # `source` is nil (or a bank_account). Stripe::StripeObject raises
  # NoMethodError for missing keys, so reading `.card` blindly crashed the
  # invoice.payment_succeeded webhook and no Payola::Sale was saved.
  describe "invoice charges paid without a card" do
    let(:stripe_helper) { StripeMock.create_test_helper }

    let(:plan) { create(:subscription_plan) }
    let(:customer) do
      Stripe::Customer.create(email: "foo", source: stripe_helper.generate_card_token, plan: plan.stripe_id)
    end
    let!(:sub) do
      create(:subscription, plan: plan, stripe_customer_id: customer.id, stripe_id: customer.subscriptions.first.id)
    end

    def invoice_event(type, charge_id)
      Stripe::Event.construct_from(
        id: "evt_bank_paid_invoice",
        type: type,
        data: {
          object: {
            id: "in_bank_paid",
            object: "invoice",
            subscription: sub.stripe_id,
            charge: charge_id,
            total: 9900,
            currency: "usd"
          }
        }
      )
    end

    def bank_charge(overrides = {})
      Stripe::Charge.construct_from({
        id: "ch_bank_paid",
        object: "charge",
        amount: 9900,
        currency: "usd",
        status: "succeeded",
        source: nil,
        balance_transaction: "txn_bank_paid",
        failure_message: nil,
        payment_method_details: {
          type: "us_bank_account",
          us_bank_account: { bank_name: "STRIPE TEST BANK", last4: "6789", account_type: "checking" }
        }
      }.merge(overrides))
    end

    before do
      allow(Stripe::BalanceTransaction).to receive(:retrieve)
        .and_return(OpenStruct.new(amount: 9900, fee: 80, currency: "usd"))
    end

    it "InvoicePaid saves and finishes the sale for a us_bank_account charge" do
      allow(Stripe::Charge).to receive(:retrieve).with("ch_bank_paid", anything).and_return(bank_charge)

      sale = nil
      expect { sale = Payola::InvoicePaid.call(invoice_event("invoice.payment_succeeded", "ch_bank_paid")) }
        .to change { Payola::Sale.count }.by(1)

      expect(sale).to be_finished
      expect(sale.stripe_id).to eq "ch_bank_paid"
      expect(sale.amount).to eq 9900
      expect(sale.fee_amount).to eq 80
      expect(sale.card_type).to be_nil
      expect(sale.card_last4).to be_nil
    end

    it "InvoicePaid handles a legacy bank_account source" do
      charge = bank_charge(
        source: { id: "ba_legacy", object: "bank_account", bank_name: "STRIPE TEST BANK", last4: "6789" },
        payment_method_details: { type: "ach_debit", ach_debit: { last4: "6789" } }
      )
      allow(Stripe::Charge).to receive(:retrieve).with("ch_bank_paid", anything).and_return(charge)

      sale = Payola::InvoicePaid.call(invoice_event("invoice.payment_succeeded", "ch_bank_paid"))

      expect(sale).to be_finished
      expect(sale.card_type).to be_nil
      expect(sale.card_last4).to be_nil
    end

    it "InvoicePaid still records card brand and last4 from payment_method_details.card" do
      charge = bank_charge(
        payment_method_details: { type: "card", card: { brand: "visa", last4: "4242", exp_month: 12, exp_year: 2030 } }
      )
      allow(Stripe::Charge).to receive(:retrieve).with("ch_bank_paid", anything).and_return(charge)

      sale = Payola::InvoicePaid.call(invoice_event("invoice.payment_succeeded", "ch_bank_paid"))

      expect(sale.card_type).to eq "visa"
      expect(sale.card_last4).to eq "4242"
    end

    it "InvoiceFailed records the failure for a us_bank_account charge" do
      charge = bank_charge(status: "failed", failure_message: "Insufficient funds")
      allow(Stripe::Charge).to receive(:retrieve).with("ch_bank_paid", anything).and_return(charge)

      sale = Payola::InvoiceFailed.call(invoice_event("invoice.payment_failed", "ch_bank_paid"))

      expect(sale).to be_errored
      expect(sale.error).to eq "Insufficient funds"
      expect(sale.card_last4).to be_nil
    end

    it "ChargeCard finishes a sale charged without a card" do
      stripe_customer = Stripe::Customer.create
      allow(Stripe::Customer).to receive(:retrieve).and_return(stripe_customer)
      allow(Stripe::Charge).to receive(:create).and_return(bank_charge)

      sale = create(:sale, state: "processing", stripe_customer_id: stripe_customer.id)
      Payola::ChargeCard.call(sale)

      sale.reload
      expect(sale).to be_finished
      expect(sale.stripe_id).to eq "ch_bank_paid"
      expect(sale.card_last4).to be_nil
      expect(sale.card_type).to be_nil
      expect(sale.card_expiration).to be_nil
    end
  end
end
