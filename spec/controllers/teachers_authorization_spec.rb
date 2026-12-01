# frozen_string_literal: true

require "rails_helper"

# Regression tests: import, request_info, upload_file, and remove_file were
# previously reachable by any logged-in teacher, allowing bulk data changes,
# status flips, and file tampering on other teachers' records.
RSpec.describe TeachersController, type: :request do
  fixtures :all

  let(:admin) { teachers(:admin) }
  let(:teacher) { teachers(:validated_teacher) }
  let(:other_teacher) { teachers(:long) }

  describe "POST /teachers/import" do
    it "is denied for a non-admin teacher" do
      log_in(teacher)
      expect {
        post import_teachers_path, params: { file: fixture_file_upload(Rails.root.join("spec/fixtures/test_file.txt"), "text/csv") }
      }.not_to change { Teacher.count }
      expect(response).to redirect_to(root_path)
      expect(flash[:danger]).to eq("Only admins can access this page.")
    end

    it "is denied when logged out" do
      post import_teachers_path
      expect(response).to redirect_to(login_path)
    end
  end

  describe "POST /teachers/:id/request_info" do
    it "is denied for a non-admin teacher acting on another teacher" do
      log_in(teacher)
      expect {
        post request_info_teacher_path(other_teacher), params: { request_reason: "gimme" }
      }.not_to change { other_teacher.reload.application_status }
      expect(response).to redirect_to(root_path)
    end

    it "is allowed for an admin" do
      log_in(admin)
      post request_info_teacher_path(other_teacher), params: { skip_email: "on" }
      expect(other_teacher.reload.application_status).to eq("info_needed")
    end
  end

  describe "file upload/removal" do
    it "denies uploading a file to another teacher's record" do
      log_in(teacher)
      expect {
        post upload_file_teacher_path(other_teacher), params: { file: fixture_file_upload(Rails.root.join("spec/fixtures/test_file.txt"), "text/plain") }
      }.not_to change { other_teacher.files.count }
      expect(response).to redirect_to(edit_teacher_path(teacher.id))
      expect(flash[:alert]).to eq("You can only edit your own information")
    end

    it "denies removing another teacher's file" do
      other_teacher.files.attach(fixture_file_upload(Rails.root.join("spec/fixtures/test_file.txt"), "text/plain"))
      file_id = other_teacher.files.first.id

      log_in(teacher)
      expect {
        delete remove_file_teacher_path(other_teacher, file_id:)
      }.not_to change { other_teacher.files.count }
      expect(response).to redirect_to(edit_teacher_path(teacher.id))
    end

    it "allows a teacher to upload and remove their own file" do
      log_in(teacher)
      post upload_file_teacher_path(teacher), params: { file: fixture_file_upload(Rails.root.join("spec/fixtures/test_file.txt"), "text/plain") }
      expect(teacher.files.count).to eq(1)

      delete remove_file_teacher_path(teacher, file_id: teacher.files.first.id)
      expect(teacher.reload.files.count).to eq(0)
    end

    it "allows an admin to remove any teacher's file" do
      other_teacher.files.attach(fixture_file_upload(Rails.root.join("spec/fixtures/test_file.txt"), "text/plain"))
      log_in(admin)
      expect {
        delete remove_file_teacher_path(other_teacher, file_id: other_teacher.files.first.id)
      }.to change { other_teacher.files.count }.from(1).to(0)
    end
  end

  describe "editing another teacher's record" do
    it "redirects to the teacher's own edit page and reports the attempt to Sentry" do
      log_in(teacher)
      expect(Sentry).to receive(:capture_message)
        .with("Unauthorized edit: teacher #{teacher.id} attempted teachers#update on teacher #{other_teacher.id}")
      expect {
        patch teacher_path(other_teacher), params: { teacher: { first_name: "Hacked" } }
      }.not_to change { other_teacher.reload.first_name }
      expect(response).to redirect_to(edit_teacher_path(teacher.id))
      expect(flash[:alert]).to eq("You can only edit your own information")
    end

    it "does not report to Sentry when a teacher edits their own record" do
      log_in(teacher)
      expect(Sentry).not_to receive(:capture_message)
      get edit_teacher_path(teacher)
      expect(response).to have_http_status(:ok)
    end

    it "does not report to Sentry when an admin edits a teacher" do
      log_in(admin)
      expect(Sentry).not_to receive(:capture_message)
      get edit_teacher_path(other_teacher)
      expect(response).to have_http_status(:ok)
    end
  end

  describe "PATCH /teachers/:id as a denied teacher" do
    it "does not update and explains why" do
      teacher.denied!
      log_in(teacher)
      expect {
        patch teacher_path(teacher), params: { teacher: { more_info: "Please reconsider" } }
      }.not_to change { teacher.reload.more_info }
      expect(response).to redirect_to(root_path)
      expect(flash[:alert]).to eq("Your application has been denied, so your information can't be updated. If you have questions, please email contact@bjc.berkeley.edu.")
    end
  end

  describe "POST /teachers (signup)" do
    let(:signup_params) do
      {
        school: { name: "New School", country: "US", city: "Berkeley", state: "CA", website: "newschool.edu",
                  school_type: "public", grade_level: "high_school" },
        teacher: { first_name: "New", last_name: "Person", status: 0, snap: "new_person",
                   personal_website: "https://example.com" },
        email: { primary: "new.person@newschool.edu" }
      }
    end
    let(:existing_email) { teacher.primary_email }

    context "when logged out" do
      it "creates a teacher for an email that is not on file" do
        expect { post teachers_path, params: signup_params }.to change { Teacher.count }.by(1)
        expect(response).to redirect_to(root_path)
      end

      it "redirects to login, naming the submitted email, when the email is already on file" do
        expect {
          post teachers_path, params: signup_params.merge(email: { primary: existing_email })
        }.not_to change { [Teacher.count, School.count, teacher.reload.first_name] }
        expect(response).to redirect_to(login_path)
        expect(flash[:notice]).to eq("An account with the email '#{existing_email}' already exists. Please log in to update your information.")
      end

      it "never shows the address on file when a secondary email is submitted" do
        EmailAddress.create!(teacher:, email: "secondary@example.edu", primary: false)
        post teachers_path, params: signup_params.merge(email: { primary: "secondary@example.edu" })
        expect(response).to redirect_to(login_path)
        expect(flash[:notice]).to include("secondary@example.edu")
        expect(flash[:notice]).not_to include(existing_email)
      end

      it "does not let the visitor reach the edit page without logging in" do
        post teachers_path, params: signup_params.merge(email: { primary: existing_email })
        get edit_teacher_path(teacher)
        expect(response).to redirect_to(login_path)
      end

      it "sends the teacher to their own edit page once they log in" do
        post teachers_path, params: signup_params.merge(email: { primary: existing_email })
        log_in(teacher)
        expect(response).to redirect_to(edit_teacher_path(teacher))
      end

      it "sends whoever logs in to their own edit page, not the matched teacher's" do
        post teachers_path, params: signup_params.merge(email: { primary: existing_email })
        log_in(other_teacher)
        expect(response).to redirect_to(edit_teacher_path(other_teacher))
      end

      it "matches an existing email regardless of case or surrounding spaces" do
        expect {
          post teachers_path, params: signup_params.merge(email: { primary: " #{existing_email.upcase} " })
        }.not_to change { Teacher.count }
        expect(response).to redirect_to(login_path)
      end
    end

    context "when logged in as a teacher" do
      before { log_in(teacher) }

      it "redirects to the teacher's edit page instead of creating a second account" do
        expect { post teachers_path, params: signup_params }.not_to change { [Teacher.count, School.count] }
        expect(response).to redirect_to(edit_teacher_path(teacher))
        expect(flash[:notice]).to eq("You already have an account. You can update your information here.")
      end

      it "does not update the teacher when they submit their own email" do
        expect {
          post teachers_path, params: signup_params.merge(email: { primary: existing_email })
        }.not_to change { teacher.reload.attributes }
        expect(response).to redirect_to(edit_teacher_path(teacher))
      end
    end

    context "when logged in as an admin" do
      before { log_in(admin) }

      it "creates a teacher for an email that is not on file" do
        expect { post teachers_path, params: signup_params }.to change { Teacher.count }.by(1)
      end

      it "redirects to the existing teacher's edit page when the email is already on file" do
        expect {
          post teachers_path, params: signup_params.merge(email: { primary: existing_email })
        }.not_to change { Teacher.count }
        expect(response).to redirect_to(edit_teacher_path(teacher))
        expect(flash[:alert]).to eq("#{teacher.full_name} already has an account with the email '#{existing_email}'.")
      end
    end
  end
end
